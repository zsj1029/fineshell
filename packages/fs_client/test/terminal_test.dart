@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

import 'harness.dart';

/// 把一行命令送进终端：只发回车（CR），不发换行（LF）。
///
/// 只发 CR 是 tmux 与 VS Code 的做法。两个原因：cmd 与 bash 都接受 CR
/// 作为回车；而在括号粘贴模式里（PowerShell 在 ConPTY 下会开，序列是
/// ESC[?2004h），成对标记之间的换行不再代表回车执行，发 CRLF 会让命令
/// 变成续行。
Future<void> _run(TerminalSession terminal, String line) =>
    terminal.write('$line\r');

/// 等到 [predicate] 成立。
Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 30),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('等待条件超时');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test('握手：拿到版本、能力与主机信息', () async {
    final pair = LinkedPair();
    final hello = await pair.client.connect();
    expect(hello.agent, isNotEmpty);
    expect(hello.version, 1);
    expect(hello.capabilities, contains('pty.v1'));
    expect(hello.capabilities, contains('exec.v1'));
    expect(hello.host.paths, Platform.isWindows ? 'windows' : 'posix');
    expect(hello.host.os, Platform.operatingSystem);
    await pair.client.close();
  });

  test('exec：标准输出、错误输出与退出码', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final ok = await pair.client.exec('echo hello');
    expect(ok.exitCode, 0);
    expect(ok.stdout.trim(), 'hello');
    expect(ok.stderr, isEmpty);

    final bad = await pair.client.exec(
      Platform.isWindows ? 'exit /b 7' : 'exit 7',
    );
    expect(bad.exitCode, 7);

    await pair.client.close();
  });

  test('exec：超时被结束', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    // `timeout` 在没有控制台输入时会立刻失败，用 ping 制造真实等待。
    final command = Platform.isWindows
        ? 'ping -n 31 127.0.0.1 >nul'
        : 'sleep 30';
    await expectLater(
      pair.client.exec(command, timeout: const Duration(milliseconds: 300)),
      throwsA(
        isA<RpcCancelled>(),
      ),
    );
    await pair.client.close();
  });

  test('pty：开终端、打印、退出码', () async {
    final pair = LinkedPair();
    final hello = await pair.client.connect();
    expect(
      (hello.features['pty'] as Map?)?['supported'],
      isTrue,
      reason: '本机应支持伪终端',
    );

    final terminal = await pair.client.openTerminal(columns: 100, rows: 30);
    expect(terminal.pid, greaterThan(0));
    expect(terminal.shell, isNotEmpty);
    expect(terminal.streamId, greaterThan(0));

    final output = StringBuffer();
    final subscription = terminal.output
        .map((b) => utf8.decode(b, allowMalformed: true))
        .listen(output.write);

    await _run(terminal, 'echo MARK-1');
    await _until(() => output.toString().contains('MARK-1'));
    expect(output.toString(), contains('MARK-1'));

    await terminal.kill(9);
    final code = await terminal.exitCode.timeout(const Duration(seconds: 30));
    expect(code, isA<int>());

    await subscription.cancel();
    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('pty：改窗口大小后仍能继续交互', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    final terminal = await pair.client.openTerminal(columns: 80, rows: 24);

    final output = StringBuffer();
    terminal.output
        .map((b) => utf8.decode(b, allowMalformed: true))
        .listen(output.write);

    await terminal.resize(120, 40);
    await terminal.resize(100, 30);

    await _run(terminal, 'echo AFTER-RESIZE');
    await _until(() => output.toString().contains('AFTER-RESIZE'));

    await terminal.kill(9);
    // 等退出码真的到手再断开，否则 pty.exit 与断线会撞在一起。
    await terminal.exitCode.timeout(const Duration(seconds: 30));
    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('未知方法返回 unsupported，连接仍可用', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    await expectLater(
      pair.client.peer.request('no.such.method'),
      throwsA(
        isA<RpcError>().having((e) => e.code, 'code', RpcError.methodNotFound),
      ),
    );
    final result = await pair.client.exec('echo still-alive');
    expect(result.stdout.trim(), 'still-alive');
    await pair.client.close();
  });

  test('断开后终端的退出码立即以 -1 收尾，不会永远挂着', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    final terminal = await pair.client.openTerminal();
    final exit = terminal.exitCode;
    pair.drop();
    // 用 -1 而不是抛错：调用方常常不 await 退出码，抛出的 Future 没人接
    // 就是未捕获异常，会把整个进程带崩（弱网测试里真实出现过）。
    expect(await exit.timeout(const Duration(seconds: 5)), -1);
  });
}
