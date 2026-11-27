// 通过真实的 ssh 连一台远端主机，跑完整的 agent 会话。
//
//   dart run tool/ssh_smoke.dart <主机> [agent 路径]
//
// 主机用 ~/.ssh/config 里的别名，或 user@host 形式。密码等认证交给系统
// ssh 自己处理（和 agent 在真实场景下的用法一致：应用不实现 ssh）。
//
// 这一步验证的是：agent 的 stdin/stdout 经过 ssh 之后，协议栈照常工作
// ——包括终端字节、UTF-8、窗口大小和退出码。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('用法：dart run tool/ssh_smoke.dart <主机> [agent 路径]');
    exit(64);
  }
  final host = args[0];
  final agent = args.length > 1 ? args[1] : 'fs-agent';

  // 和 agent 文档里的那组参数一致：不要 pty、关掉转义、保活。
  final ssh = await Process.start('ssh', [
    '-T',
    '-e',
    'none',
    '-o',
    'BatchMode=no',
    '-o',
    'ServerAliveInterval=15',
    '-o',
    'ServerAliveCountMax=3',
    '-o',
    'ConnectTimeout=20',
    host,
    '--',
    agent,
  ]);
  ssh.stderr.transform(utf8.decoder).listen((line) {
    stdout.write('[ssh] $line');
  });

  final client = _clientFor(ssh);
  

  var failures = 0;
  void check(String name, bool ok, [String? detail]) {
    stdout.writeln('${ok ? '  ok   ' : '  FAIL '} $name${ok || detail == null ? '' : ' — $detail'}');
    if (!ok) failures++;
  }

  try {
    final hello = await client.connect();
    check('握手（经 ssh）', true);
    stdout.writeln('     agent=${hello.agent} host=${hello.host.os}/${hello.host.arch} paths=${hello.host.paths}');

    final result = await client.exec('echo via-ssh && uname -s');
    check('exec 经 ssh 拿到输出', result.stdout.contains('via-ssh'));
    check('exec 退出码为 0', result.exitCode == 0, '实际 ${result.exitCode}');

    final terminal = await client.openTerminal(columns: 120, rows: 40);
    final output = StringBuffer();
    terminal.output
        .map((b) => utf8.decode(b, allowMalformed: true))
        .listen(output.write);

    await terminal.write('echo TERM-\$(printf "OK")\r');
    await _until(output, (t) => t.contains('TERM-OK'));

    // 中文与 emoji 穿过 ssh 与终端后仍是原样。
    await terminal.write('echo 中文-😀\r');
    await _until(output, (t) => t.contains('中文-😀'));
    check('终端里 UTF-8 与 emoji 正确', true);

    await terminal.write('exit 3\r');
    final code = await terminal.exitCode.timeout(
      const Duration(seconds: 20),
      onTimeout: () => -1,
    );
    check('终端退出码透传', code == 3, '实际 $code');

    // ---- 文件 ----
    final home = client.home;
    check('拿到远端家目录', home != null && home.isNotEmpty, 'home=$home');
    final paths = client.paths;
    stdout.writeln('     paths=${paths.style} home=$home');

    final probeDir = paths.join(home ?? '/tmp', '.fs-smoke-${DateTime.now().millisecondsSinceEpoch}');
    await client.makeDirectory(probeDir);
    check('建目录', (await client.stat(probeDir)).isDirectory);

    final file = paths.join(probeDir, 'a.txt');
    final payload = Uint8List.fromList(utf8.encode('中文 hello 😀'));
    await client.write(file, payload);
    check('写文件后读回一致', _sameBytes(await client.read(file), payload));

    final listing = await client.list(probeDir);
    check('列目录看到刚写的文件', listing.any((e) => e.name == 'a.txt'),
        '列表：${listing.map((e) => e.name).join(", ")}');

    final renamed = paths.join(probeDir, 'b.txt');
    await client.rename(file, renamed);
    check('改名', (await client.stat(renamed)).name == 'b.txt');

    await client.delete(probeDir, recursive: true);
    var gone = false;
    try {
      await client.stat(probeDir);
    } on FileNotFoundFailure {
      gone = true;
    }
    check('递归删除', gone);
  } on Object catch (error) {
    check('会话', false, '$error');
  } finally {
    await client.close();
    ssh.kill();
  }

  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

Future<void> _until(
  StringBuffer output,
  bool Function(String) predicate, {
  Duration timeout = const Duration(seconds: 25),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate(output.toString())) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('超时，当前输出：${jsonEncode(output.toString())}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

/// 两段字节是否相同。
bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 把一个子进程当作传输：stdout 进、stdin 出。
AgentClient _clientFor(Process process) => AgentClient(
  ChannelLink(
    input: process.stdout.cast<List<int>>(),
    write: (bytes) {
      try {
        process.stdin.add(bytes);
      } on Object {
        // 管道已关。
      }
    },
    close: () => process.kill(),
  ),
);
