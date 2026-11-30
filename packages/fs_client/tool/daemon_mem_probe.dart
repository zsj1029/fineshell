// 诊断：agent 进程的 RSS 随「反复调 net.listen」或「大量终端输出」怎么变。
//
//   dart run tool/daemon_mem_probe.dart <主机> <agent 路径> net      # 只调 net.listen
//   dart run tool/daemon_mem_probe.dart <主机> <agent 路径> 20       # 20 MB 终端输出
//
// RSS 直接读 /proc：exec 起的 shell 的 `$PPID` 就是服务这次会话的 agent
// 进程（一次性模式是 agent 本身，守护进程模式是守护进程），不调用 ps。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 3) {
    stderr.writeln(
      '用法：dart run tool/daemon_mem_probe.dart <主机> <agent 路径> net|<MB>',
    );
    exit(64);
  }
  final host = args[0];
  final agentPath = args[1];
  final mode = args[2];
  final netOnly = mode == 'net';
  final megabytes = int.tryParse(args[2]) ?? 0;

  final process = await Process.start('ssh', [
    '-T',
    '-e',
    'none',
    '-o',
    'BatchMode=no',
    '-o',
    'ConnectTimeout=25',
    host,
    '--',
    agentPath,
  ]);
  final client = AgentClient(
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
  process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((
    line,
  ) {
    // 只转发 agent 自己的诊断行（FS_NET_LOG=1 时才有）。
    if (line.contains('[net]')) stderr.write('  $line\n');
  });

  /// exec 的 shell 的父进程就是 agent/守护进程；读它的 VmRSS。
  Future<int?> rssKb() async {
    final result = await client.exec(
      'grep VmRSS /proc/\$PPID/status; tr "\\0" " " < /proc/\$PPID/cmdline; echo',
    );
    final match = RegExp(r'VmRSS:\s+(\d+)')
        .firstMatch(result.stdout.toString());
    return match == null ? null : int.parse(match.group(1)!);
  }

  Future<String> hostCmdline() async {
    final result = await client.exec('tr "\\0" " " < /proc/\$PPID/cmdline');
    return result.stdout.toString().trim();
  }

  void report(String label, int? kb) {
    final mb = kb == null ? '?' : (kb / 1024).toStringAsFixed(1);
    stdout.writeln('  $label: $mb MB');
  }

  try {
    await client.connect().timeout(const Duration(seconds: 30));
    stdout.writeln('  宿主进程：${await hostCmdline()}');
    report('基线', await rssKb());

    if (netOnly || mode == 'exec' || mode == 'proc') {
      // 轮次/间隔/报告频率可用环境变量调，长时间轮询测试用。
      final rounds =
          int.tryParse(Platform.environment['PROBE_ROUNDS'] ?? '') ?? 40;
      final interval = Duration(
        milliseconds:
            int.tryParse(Platform.environment['PROBE_INTERVAL_MS'] ?? '') ?? 3000,
      );
      final reportEvery =
          int.tryParse(Platform.environment['PROBE_REPORT_EVERY'] ?? '') ?? 5;
      for (var i = 1; i <= rounds; i++) {
        final watch = Stopwatch()..start();
        if (mode == 'exec') {
          await client.exec('true');
        } else if (mode == 'proc') {
          await client.processes(limit: 50);
        } else {
          await client.network();
        }
        watch.stop();
        if (i == 1 || i % reportEvery == 0) {
          report('第 $i 次 $mode（${watch.elapsedMilliseconds}ms）', await rssKb());
        }
        await Future<void>.delayed(interval);
      }
      for (final wait in [30]) {
        await Future<void>.delayed(Duration(seconds: wait));
        report('停止后空闲 ${wait}s', await rssKb());
      }
      await client.close();
      process.kill();
      exit(0);
    }

    final terminal = await client.openTerminal(columns: 120, rows: 40);
    var lines = 0;
    final subscription = terminal.output.listen((chunk) {
      for (final byte in chunk) {
        if (byte == 10) lines++;
      }
    });

    final targetLines = megabytes * 10000; // 每行约 100 字节
    stdout.writeln('  吐 $megabytes MB（$targetLines 行）…');
    await terminal.write(
      'i=1; while [ \$i -le $targetLines ]; do printf "%0100d\\n" \$i; '
      'i=\$((i+1)); done; echo FLOW-DONE\r',
    );

    var peak = 0;
    final deadline = DateTime.now().add(const Duration(minutes: 4));
    while (lines < targetLines && DateTime.now().isBefore(deadline)) {
      final kb = await rssKb();
      if (kb != null && kb > peak) peak = kb;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    subscription.cancel();
    stdout.writeln('  收到 $lines 行；峰值 ${(peak / 1024).toStringAsFixed(1)} MB');
    report('输出结束', await rssKb());

    await terminal.kill(9);
    for (final wait in [10, 30, 60]) {
      await Future<void>.delayed(Duration(seconds: wait));
      report('关闭终端后空闲 ${wait}s', await rssKb());
    }
  } on Object catch (error) {
    stderr.writeln('失败：$error');
  } finally {
    await client.close();
    process.kill();
  }
  exit(0);
}
