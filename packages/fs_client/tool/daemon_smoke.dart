// 守护进程验证：拔网线之后会话还在不在。
//
//   dart run tool/daemon_smoke.dart <主机> <agent 路径>
//
// 验证整个架构里最关键的一条：
//
//   1. 连上，在终端里起一个会跑很久的命令（模拟「用户在用」）；
//   2. 杀掉本机的 ssh 进程（等价于拔网线）；
//   3. 重连——**同一个会话 id，同一条通道**；
//   4. 确认终端里那个命令的输出还在继续。
//
// 第 4 步是分水岭：没有守护进程时，重连得到的是一个全新 shell，之前的
// 进程早被杀了。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/daemon_smoke.dart <主机> <agent 路径>');
    exit(64);
  }
  final host = args[0];
  final agentPath = args[1];
  final sessionId = _hexId();

  var failures = 0;
  void check(String name, bool ok, [String? detail]) {
    stdout.writeln(
      '  ${ok ? 'ok  ' : 'FAIL'}  $name${ok || detail == null ? '' : ' — $detail'}',
    );
    if (!ok) failures++;
  }

  Process? firstProcess;
  Process? secondProcess;
  AgentClient? client;

  try {
    // ---- 1. 连上并起一个长命令 ----
    firstProcess = await _startSsh(host, agentPath, sessionId);
    client = _clientFor(firstProcess);
    final hello = await client.connect().timeout(const Duration(seconds: 40));
    check('第一次连接并握手', true, 'agent=${hello.agent}');

    final terminal = await client.openTerminal(columns: 100, rows: 30);
    final output = StringBuffer();
    terminal.output
        .map((b) => utf8.decode(b, allowMalformed: true))
        .listen(output.write, onError: (Object _) {});

    // 每 0.3 秒打一行。断线期间它在远端继续跑。
    await terminal.write(
      'i=0; while [ \$i -lt 200 ]; do i=\$((i+1)); echo TICK-\$i; sleep 0.3; done\r',
    );
    final running = await _until(
      () => output.toString().contains('TICK-3'),
      timeout: const Duration(seconds: 25),
    );
    check('终端在跑（看到 TICK-3）', running);

    final beforeKill = _lastTick(output.toString());

    // ---- 2. 拔网线 ----
    stdout.writeln('     杀掉本机 ssh（等价于拔网线）…');
    firstProcess.kill(ProcessSignal.sigkill);
    await Future<void>.delayed(const Duration(seconds: 4));

    // ---- 3. 用同一个会话 id 重连 ----
    //
    // **复用同一条通道**，只把新 ssh 进程接上去。不能新建 AgentClient：
    // 通道的计数、未确认队列、已登记的流都在它里面，新建会让计数从 0
    // 开始，与服务端对不上，直接被判 mismatch。
    stdout.writeln('     用同一个会话 id 重连（复用通道）…');
    secondProcess = await _startSsh(host, agentPath, sessionId);
    await client.reattach(
      ChannelLink(
        input: secondProcess.stdout.cast<List<int>>(),
        write: (bytes) {
          try {
            secondProcess!.stdin.add(bytes);
          } on Object {
            // 管道已关。
          }
        },
        close: () => secondProcess!.kill(),
      ),
    ).timeout(const Duration(seconds: 30));
    check('重连接回既有会话', true);

    // ---- 4. 关键：会话还在吗 ----
    // 同一条输出流只能订阅一次，所以沿用第一次那个订阅（output 持续
    // 累加）。看 TICK 编号有没有真的继续往上走。
    final resumed = await _until(
      () {
        final match = RegExp(r'TICK-(\d+)').allMatches(output.toString());
        if (match.isEmpty) return false;
        return int.parse(match.last.group(1)!) > beforeKill;
      },
      timeout: const Duration(seconds: 40),
    );
    check(
      '会话活下来了（TICK 编号继续往上走）',
      resumed,
      '断线前到 TICK-$beforeKill，现在：${_tickList(output.toString())}',
    );

    // ---- 5. 断线期间的输出没有丢 ----
    final ticks = _tickNumbers(output.toString());
    var gaps = 0;
    for (var i = 1; i < ticks.length; i++) {
      if (ticks[i] - ticks[i - 1] > 1) gaps++;
    }
    check(
      '重连后收到的 TICK 连续（没有丢消息）',
      gaps == 0,
      '不连续 $gaps 处：${_tickList(output.toString())}',
    );

    // 收尾：杀掉远端那个循环。
    try {
      await terminal.kill(1);
    } on Object {
      // 忽略。
    }
  } on Object catch (error, stack) {
    check('守护进程测试', false, '$error');
    stderr.writeln(stack);
  } finally {
    firstProcess?.kill();
    secondProcess?.kill();
    await client?.close();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

Future<Process> _startSsh(String host, String agentPath, String sessionId) =>
    Process.start('ssh', [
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
      'ConnectTimeout=25',
      host,
      '--',
      agentPath,
      '--session',
      sessionId,
    ]);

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

int _lastTick(String text) {
  final match = RegExp(r'TICK-(\d+)').allMatches(text);
  return match.isEmpty ? 0 : int.parse(match.last.group(1)!);
}

List<int> _tickNumbers(String text) => [
  for (final match in RegExp(r'TICK-(\d+)').allMatches(text))
    int.parse(match.group(1)!),
];

String _tickList(String text) {
  final numbers = _tickNumbers(text);
  if (numbers.length <= 12) return '$numbers';
  return '[${numbers.take(6).join(', ')}, …, '
      '${numbers.skip(numbers.length - 6).join(', ')}]';
}

Future<bool> _until(
  bool Function() predicate, {
  required Duration timeout,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  return true;
}

String _hexId() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}
