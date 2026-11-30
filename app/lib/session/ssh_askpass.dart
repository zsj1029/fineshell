/// 把 ssh 的认证提问交给应用：密码、密钥口令。
///
/// 移植自 BaoCode 的 `packages/bao_remote/lib/src/client/ssh_askpass.dart`
/// （MIT，来源与授权见 VENDOR.md）。做法是让 ssh 运行一个 askpass 脚本：
/// 脚本把提示写进本次运行的临时目录，应用轮询该目录、弹窗拿到答案，再
/// 把答案写回去；脚本把答案打到 stdout 交给 ssh。
///
/// 为什么不用 stdin：ssh 的密码提示读的是控制台/终端，不读 stdin。Flutter
/// 桌面应用没有可读的终端，所以必须走 `SSH_ASKPASS`。文件方式比 socket
/// 简单：脚本只需要 `sh`（Windows 上是 `cmd` + PowerShell）。
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// ssh 正在问什么：[text] 是它自己的提示（`root@host's password: `），
/// [retry] 为真表示同一句刚刚问过、上次的答案被拒了。
class SshPrompt {
  const SshPrompt(this.text, {this.retry = false});

  final String text;
  final bool retry;

  /// 是否在问“是否接受这台主机的主机密钥”。这不是登录问题，不交给用户
  /// 输入密码；和 BatchMode 一样直接拒绝。
  bool get isHostKey =>
      text.contains('continue connecting') || text.contains('(yes/no');
}

/// 回答 [prompt]；返回 null 表示用户取消。
typedef SshPrompter = Future<String?> Function(SshPrompt prompt);

/// 一次会话共用的 askpass 脚本目录。
class SshAskpass {
  SshAskpass({
    this.pollInterval = const Duration(milliseconds: 100),
    bool? windows,
  }) : windows = windows ?? Platform.isWindows;

  /// 是否生成 Windows 的脚本（`cmd` + PowerShell），而不是 `sh` 的。
  final bool windows;

  final Duration pollInterval;

  Future<Directory>? _root;
  int _runs = 0;

  /// 这次会话里已经问过的提示 → 答案。
  ///
  /// 重连时 ssh 会再问一次同样的 `password:`；用户不该为同一个会话反复
  /// 输入。答案被拒时 [SshPrompt.retry] 为真，先丢掉旧答案再问。
  final Map<String, String> _answers = {};

  /// `sh` 脚本：把提示写到 `prompt.<pid>`（先写临时文件再改名，避免读到
  /// 半截），然后等 `answer.<pid>`：`1` 加答案，或 `0` 表示没有答案。
  /// 十分钟没有答案、或本次运行的目录没了（ssh 已经结束），就放弃。
  static const script = r'''#!/bin/sh
d="$FS_ASKPASS_DIR"
[ -d "$d" ] || exit 1
umask 077
printf '%s' "$1" > "$d/prompt.$$.tmp" && mv -f "$d/prompt.$$.tmp" "$d/prompt.$$" || exit 1
i=0
while [ ! -f "$d/answer.$$" ]; do
  i=$((i + 1))
  [ "$i" -gt 6000 ] && exit 1
  [ -d "$d" ] || exit 1
  sleep 0.1
done
a=$(cat "$d/answer.$$")
rm -f "$d/answer.$$"
case "$a" in
  1*) printf '%s\n' "${a#1}" ;;
  *) exit 1 ;;
esac
''';

  /// Windows 上 ssh 运行 `askpass.cmd`，由它转给 [powershellScript]。
  /// PowerShell 用完整路径：PATH 上可能有一个失效的别名（BaoCode 踩过）。
  static const windowsScript =
      '@echo off\r\n'
      'set "ps=%SystemRoot%\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"\r\n'
      'if not exist "%ps%" set "ps=powershell.exe"\r\n'
      '"%ps%" -NoProfile -NonInteractive -ExecutionPolicy Bypass '
      '-File "%~dp0askpass.ps1" %*\r\n'
      'exit /b %ERRORLEVEL%\r\n';

  /// [script] 的 PowerShell 版本：提示来自参数，答案以 UTF-8 写 stdout。
  static const powershellScript = r'''
$d = $env:FS_ASKPASS_DIR
if (-not $d -or -not (Test-Path -LiteralPath $d -PathType Container)) { exit 1 }
$utf8 = New-Object System.Text.UTF8Encoding $false
$prompt = $args -join ' '
$file = Join-Path $d "prompt.$PID"
$answer = Join-Path $d "answer.$PID"
try {
  [IO.File]::WriteAllText("$file.tmp", $prompt, $utf8)
  [IO.File]::Move("$file.tmp", $file)
} catch { exit 1 }
$i = 0
while (-not (Test-Path -LiteralPath $answer)) {
  $i++
  if ($i -gt 6000) { exit 1 }
  if (-not (Test-Path -LiteralPath $d -PathType Container)) { exit 1 }
  Start-Sleep -Milliseconds 100
}
$a = [IO.File]::ReadAllText($answer, $utf8)
Remove-Item -LiteralPath $answer -Force
if (-not $a.StartsWith('1')) { exit 1 }
$bytes = $utf8.GetBytes($a.Substring(1) + "`n")
$out = [Console]::OpenStandardOutput()
$out.Write($bytes, 0, $bytes.Length)
$out.Flush()
exit 0
''';

  String get _scriptName => windows ? 'askpass.cmd' : 'askpass.sh';

  /// 脚本目录只建一次；权限只给当前用户（POSIX 上 `mkdtemp` + chmod 700）。
  Future<Directory> get _folder => _root ??= () async {
    final root = await Directory.systemTemp.createTemp('finalshell-askpass-');
    final file = File(p.join(root.path, _scriptName));
    if (windows) {
      await file.writeAsString(windowsScript, flush: true);
      await File(p.join(root.path, 'askpass.ps1'))
          .writeAsString(powershellScript, flush: true);
    } else {
      await file.writeAsString(script, flush: true);
      await Process.run('chmod', ['700', root.path, file.path]);
    }
    return root;
  }();

  /// 为一次 ssh 运行开一个问答目录；[prompter] 回答它的提问。
  Future<AskpassRun> start(SshPrompter prompter) async {
    final root = await _folder;
    final folder = await Directory(p.join(root.path, '${_runs++}')).create();
    return AskpassRun._(
      _remembering(prompter),
      folder,
      p.join(root.path, _scriptName),
      pollInterval,
    );
  }

  /// 同一个提示只问一次；被拒（[SshPrompt.retry]）时重新问。
  SshPrompter _remembering(SshPrompter prompter) => (prompt) async {
    if (prompt.retry) {
      _answers.remove(prompt.text);
    } else {
      final cached = _answers[prompt.text];
      if (cached != null) return cached;
    }
    final answer = await prompter(prompt);
    if (answer != null) _answers[prompt.text] = answer;
    return answer;
  };

  /// 认证被拒后丢掉缓存：否则重连会一直拿错误答案重试。
  void forget() => _answers.clear();

  /// 删掉脚本目录；会话结束时调用。
  Future<void> dispose() async {
    final root = _root;
    _root = null;
    _answers.clear();
    if (root == null) return;
    try {
      await (await root).delete(recursive: true);
    } on FileSystemException {
      // 已经没了。
    }
  }

  /// `ssh -V` 的版本是否 OpenSSH 8.4 或更新（`SSH_ASKPASS_REQUIRE=force`
  /// 从 8.4 开始支持）。更老的 Windows ssh 只从控制台读密码。
  static bool takesForcedAskpass(String version) {
    final match = RegExp(r'OpenSSH_(?:for_Windows_)?(\d+)\.(\d+)')
        .firstMatch(version);
    if (match == null) return false;
    final major = int.parse(match[1]!);
    final minor = int.parse(match[2]!);
    return major > 8 || (major == 8 && minor >= 4);
  }
}

/// 一次 ssh 运行的提问，登录期间一直回答。
class AskpassRun {
  AskpassRun._(this._prompter, this._folder, String script, Duration interval)
    : environment = {
        'SSH_ASKPASS': script,
        // OpenSSH 8.4+：即使没有 DISPLAY 也用 askpass。
        'SSH_ASKPASS_REQUIRE': 'force',
        'FS_ASKPASS_DIR': _folder.path,
      } {
    _timer = Timer.periodic(interval, (_) => _poll());
  }

  final SshPrompter _prompter;
  final Directory _folder;

  /// 交给 `ssh` 子进程的环境。
  final Map<String, String> environment;

  late final Timer _timer;
  final Set<String> _answering = {};
  String? _last;
  bool _closed = false;

  /// 用户取消过一次。
  bool get cancelled => _cancelled;
  bool _cancelled = false;

  /// 这次运行里 ssh 问过登录问题（不是主机密钥）。
  bool get prompted => _prompted;
  bool _prompted = false;

  /// 还有提问在等答案。
  bool get waiting => _answering.isNotEmpty;

  /// 用户取消时通知一次：ssh 会把取消当成错误答案再问，所以要结束它。
  void Function()? onCancelled;

  /// 用户正在被问，或刚回答完 [within] 内：说明 ssh 在登录，不是卡死。
  bool busy(Duration within) =>
      _answering.isNotEmpty ||
      (_answered != null && DateTime.now().difference(_answered!) < within);
  DateTime? _answered;

  void _poll() {
    if (_closed) return;
    final List<FileSystemEntity> entries;
    try {
      entries = _folder.listSync();
    } on FileSystemException {
      return;
    }
    for (final entry in entries) {
      final name = p.basename(entry.path);
      final match = RegExp(r'^prompt\.(\d+)$').firstMatch(name);
      if (match == null || !_answering.add(name)) continue;
      unawaited(_answer(File(entry.path), match[1]!));
    }
  }

  Future<void> _answer(File prompt, String pid) async {
    String? answer;
    try {
      final text = await prompt.readAsString();
      await prompt.delete();
      final asked = SshPrompt(text, retry: text == _last);
      _last = text;
      // 取消过就不再问；主机密钥不在这里接受，直接拒绝。
      if (_cancelled) {
        answer = null;
      } else if (asked.isHostKey) {
        answer = 'no';
      } else {
        _prompted = true;
        answer = await _prompter(asked);
      }
    } on Object {
      answer = null;
    } finally {
      _answering.remove(p.basename(prompt.path));
      _answered = DateTime.now();
    }
    final cancelling = answer == null && !_cancelled;
    if (answer == null) _cancelled = true;
    if (_closed) return;
    try {
      final file = File(p.join(_folder.path, 'answer.$pid'));
      final part = File('${file.path}.tmp');
      await part.writeAsString(answer == null ? '0' : '1$answer', flush: true);
      await part.rename(file.path);
    } on FileSystemException {
      // 本次运行已经没了。
    }
    // 脚本拿到答案后就别再等了。
    if (cancelling && !_closed) onCancelled?.call();
  }

  /// 停止回答，并删掉这次运行留下的东西。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer.cancel();
    try {
      await _folder.delete(recursive: true);
    } on FileSystemException {
      // 已经没了。
    }
  }
}
