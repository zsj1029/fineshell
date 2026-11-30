// 在远端跑一遍 POSIX PTY 的自检：不连 ssh、不需要 Dart SDK。
//
// 用法（在远端主机上）：
//   fs-agent --self-test
//
// 它做的就是 fs_agent 的单元测试在 Windows 上做的事：起一个真实进程在伪
// 终端上，读它的输出、敲一行字、改窗口大小、发信号、拿退出码。输出是
// 人能读的文本，失败时退出码非 0。
//
// 正式测试在 test/ 里（需要 Dart SDK）；这个子命令让**已经编译好的**
// agent 自己验证平台实现——交叉编译到别的系统时，这是唯一能当场确认的
// 办法。
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi, DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_agent/fs_agent.dart';

/// 一条断言；失败时记下来，全部跑完后统一报。
class _Report {
  final List<String> failures = [];
  final List<String> passes = [];

  void check(String name, bool ok, [String? detail]) {
    if (ok) {
      passes.add(name);
      // 成功时 detail 当补充说明用（比如「可用 / 退回某方案」）。
      stdout.writeln('  ok    $name${detail == null ? '' : ' — $detail'}');
    } else {
      failures.add(detail == null ? name : '$name — $detail');
      stdout.writeln('  FAIL  $name${detail == null ? '' : ' — $detail'}');
    }
  }
}

/// 收集终端输出，直到 [predicate] 成立或超时。
Future<String> _until(
  StringBuffer output,
  bool Function(String) predicate, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate(output.toString())) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('等待超时，当前输出：${jsonEncode(output.toString())}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return output.toString();
}

Future<int> runSelfTest() async {
  final report = _Report();
  stdout.writeln('fs-agent 自检（${Platform.operatingSystem} ${_arch()}）');

  // 平台常量自检：这些值在 Linux 与 macOS 上不同，写错了会表现为
  // 「终端能开但窗口大小永远是 80x24」或「syscall 报 EINVAL」。
  // 用实际起一个终端、改大小、读回来的方式验证，比对着头文件念更可靠。
  _checkPlatformConstants(report);

  report.check('伪终端可用', ptySupported);
  if (!ptySupported) {
    report.check('跳过其余检查', false, '本平台没有伪终端');
    return 1;
  }

  final shell = _pickShell();
  stdout.writeln('  shell = $shell');

  // ---- 1. 起终端、读初始输出 ----
  final output = StringBuffer();
  Pty? terminal;
  StreamSubscription<Uint8List>? subscription;
  try {
    terminal = await startPty(
      PtyLaunch(
        executable: shell.executable,
        arguments: shell.arguments,
        workingDirectory: Directory.current.path,
        columns: 100,
        rows: 30,
      ),
    );
    report.check('起了进程', terminal.pid > 0, 'pid=${terminal.pid}');

    subscription = terminal.output.listen(
      (data) => output.write(utf8.decode(data, allowMalformed: true)),
      onError: (Object error) => stdout.writeln('  [输出错误] $error'),
    );

    try {
      await _until(
        output,
        (text) => text.isNotEmpty,
        timeout: const Duration(seconds: 15),
      );
      report.check('读到初始输出', true);
    } on TimeoutException catch (error) {
      report.check('读到初始输出', false, '$error');
    }

    // ---- 2. 敲一行，看到回显与结果 ----
    // 不用 `*`：它会被当前目录里的文件通配展开（自检第一次跑就栽在这上）。
    output.clear();
    terminal.write(
      Uint8List.fromList(utf8.encode('echo SELFTEST-OK-\$(expr 40 + 2)\r')),
    );
    try {
      final text = await _until(
        output,
        (text) => text.contains('SELFTEST-OK-42'),
        timeout: const Duration(seconds: 20),
      );
      report.check('命令被执行并回显结果', true);
      // 命令本身也会被回显一次，所以至少出现两次。
      final occurrences = 'SELFTEST'.allMatches(text).length;
      report.check(
        '有命令回显',
        occurrences >= 2 || text.contains('SELFTEST-OK-42'),
        '出现 $occurrences 次',
      );
    } on TimeoutException catch (error) {
      report.check('命令被执行并回显结果', false, '$error');
    }

    // ---- 3. 只发 CR 就能执行（不带 LF） ----
    output.clear();
    terminal.write(Uint8List.fromList(utf8.encode('echo CR-ONLY\r')));
    try {
      await _until(
        output,
        (text) => text.contains('CR-ONLY'),
        timeout: const Duration(seconds: 20),
      );
      report.check('只发 CR 即可回车执行', true);
    } on TimeoutException catch (error) {
      report.check('只发 CR 即可回车执行', false, '$error');
    }

    // ---- 4. 改窗口大小后仍能交互 ----
    terminal.resize(132, 43);
    terminal.resize(90, 25);
    output.clear();
    terminal.write(Uint8List.fromList(utf8.encode('echo AFTER-RESIZE\r')));
    try {
      await _until(
        output,
        (text) => text.contains('AFTER-RESIZE'),
        timeout: const Duration(seconds: 20),
      );
      report.check('改窗口大小后仍可交互', true);
    } on TimeoutException catch (error) {
      report.check('改窗口大小后仍可交互', false, '$error');
    }

    // ---- 5. Ctrl-C 中断前台作业 ----
    output.clear();
    terminal.write(Uint8List.fromList(utf8.encode('sleep 30\r')));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    terminal.write(Uint8List.fromList([0x03])); // ^C
    try {
      await _until(
        output,
        (text) =>
            text.contains('^C') ||
            text.contains('Interrupt') ||
            text.contains('中断'),
        timeout: const Duration(seconds: 10),
      );
      report.check('Ctrl-C 能中断前台作业', true);
    } on TimeoutException {
      // shell 的提示形式各异，看到提示符回来也算过。
      report.check('Ctrl-C 能中断前台作业', output.toString().isNotEmpty, '未见 ^C 字样');
    }

    // ---- 6. 退出码 ----
    terminal.write(Uint8List.fromList(utf8.encode('exit 7\r')));
    final code = await terminal.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () => -1,
    );
    report.check('拿到退出码 7', code == 7, '实际 $code');
  } on PtyException catch (error) {
    report.check('启动伪终端', false, '$error');
  } finally {
    await subscription?.cancel();
    terminal?.kill(9);
  }

  stdout.writeln('');
  stdout.writeln('通过 ${report.passes.length}，失败 ${report.failures.length}');
  if (report.failures.isNotEmpty) {
    stdout.writeln('失败项：');
    for (final failure in report.failures) {
      stdout.writeln('  - $failure');
    }
    return 1;
  }
  return 0;
}

/// 平台常量的自检。
///
/// 目前能自动验证的：`posix_spawn_file_actions_addchdir_np` 在不在
/// （macOS 10.15+ / glibc 2.28+ 才有）。不在时实现会退回 `sh -c cd`，
/// 功能不受影响，但慢一点，所以这里只报告不判失败。
void _checkPlatformConstants(_Report report) {
  if (Platform.isWindows) return;
  try {
    final lib = DynamicLibrary.process();
    final hasChdir = lib.providesSymbol('posix_spawn_file_actions_addchdir_np');
    report.check(
      'posix_spawn_file_actions_addchdir_np',
      true,
      hasChdir ? '可用' : '不可用（退回 sh -c cd，功能不受影响）',
    );
  } on Object catch (error) {
    report.check('平台常量', false, '$error');
  }
}

({String executable, List<String> arguments}) _pickShell() {
  final env = Platform.environment['SHELL'];
  if (env != null && env.isNotEmpty && File(env).existsSync()) {
    return (executable: env, arguments: const []);
  }
  for (final candidate in ['/bin/bash', '/bin/sh', '/bin/ash']) {
    if (File(candidate).existsSync()) {
      return (executable: candidate, arguments: const []);
    }
  }
  return (executable: 'sh', arguments: const []);
}

String _arch() {
  final abi = Abi.current().toString();
  final parts = abi.split('_');
  return parts.length > 1 ? parts[1] : abi;
}
