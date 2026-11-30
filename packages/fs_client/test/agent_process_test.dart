@Tags(['e2e'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

/// 编译好的 agent（`dart run tool/build_agent.dart` 生成）。
String get _agentExecutable {
  final name = Platform.isWindows ? 'fs-agent.exe' : 'fs-agent';
  return '${Directory.current.path}/../../build/$name';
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

void main() {
  setUpAll(() {
    final path = _agentExecutable;
    if (!File(path).existsSync()) {
      throw StateError('找不到 $path，先执行 dart run tool/build_agent.dart');
    }
  });

  test('和真实 agent 进程握手', () async {
    final agent = await Process.start(_agentExecutable, []);
    final client = _clientFor(agent);
    try {
      final hello = await client.connect();
      // 版本号每次发版都会变，这里只校验格式；具体值由 agent 决定。
      expect(hello.agent, matches(r'^\d+\.\d+\.\d+$'));
      expect(hello.version, 1);
      expect(hello.capabilities, containsAll(['pty.v1', 'exec.v1', 'fs.v1']));
      expect(hello.host.paths, Platform.isWindows ? 'windows' : 'posix');
      expect(client.home, isNotEmpty);
    } finally {
      await client.close();
      agent.kill();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('在真实 agent 上跑命令', () async {
    final agent = await Process.start(_agentExecutable, []);
    final client = _clientFor(agent);
    try {
      await client.connect();
      final result = await client.exec('echo process-level');
      expect(result.exitCode, 0);
      expect(result.stdout.trim(), 'process-level');
    } finally {
      await client.close();
      agent.kill();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('在真实 agent 上开终端并交互', () async {
    final agent = await Process.start(_agentExecutable, []);
    final client = _clientFor(agent);
    try {
      await client.connect();
      final terminal = await client.openTerminal(columns: 100, rows: 30);

      final output = StringBuffer();
      terminal.output
          .map((b) => utf8.decode(b, allowMalformed: true))
          .listen(output.write, onError: (Object _) {});

      await terminal.write('echo REAL-PROCESS\r');
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      while (!output.toString().contains('REAL-PROCESS')) {
        if (DateTime.now().isAfter(deadline)) {
          fail('没等到终端输出：${jsonEncode(output.toString())}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      await terminal.kill(9);
      await terminal.exitCode.timeout(const Duration(seconds: 30));
    } finally {
      await client.close();
      agent.kill();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('agent 的 stdout 里只有协议行', () async {
    final agent = await Process.start(_agentExecutable, []);
    final raw = <int>[];
    final client = AgentClient(
      ChannelLink(
        input: agent.stdout.cast<List<int>>().map((bytes) {
          raw.addAll(bytes);
          return bytes;
        }),
        write: (bytes) => agent.stdin.add(bytes),
        close: () => agent.kill(),
      ),
    );
    try {
      await client.connect();
      await client.exec('echo stdout-clean');
    } finally {
      await client.close();
      agent.kill();
      await agent.exitCode;
    }

    // 每一行都必须是 H<n>、A<n>、:<seq>|...，或一条 JSON。
    final text = utf8.decode(raw, allowMalformed: true);
    for (final line in const LineSplitter().convert(text)) {
      if (line.isEmpty) continue;
      final ok =
          line.startsWith('H') ||
          line.startsWith('A') ||
          line.startsWith(':') ||
          line.trimLeft().startsWith('{');
      expect(ok, isTrue, reason: 'stdout 里出现了非协议内容：$line');
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
