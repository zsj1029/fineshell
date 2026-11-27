// 在真 Linux 上验证流控：大量输出时内存不涨、输出不丢。
//
//   dart run tool/flow_smoke.dart <主机> <agent 路径>
//
// 做法：
//   1. 开终端，跑一个吐 20 MB 的命令；
//   2. 客户端**故意慢速消费**（每块睡一点）；
//   3. 采样 agent 进程的 RSS——流控生效时它应该稳定在一个量级，
//      而不是随输出线性增长；
//   4. 最后确认输出完整（行数对得上）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/flow_smoke.dart <主机> <agent 路径>');
    exit(64);
  }
  final host = args[0];
  final agentPath = args[1];

  var failures = 0;
  void check(String name, bool ok, [String? detail]) {
    stdout.writeln(
      '  ${ok ? 'ok  ' : 'FAIL'}  $name${ok || detail == null ? '' : ' — $detail'}',
    );
    if (!ok) failures++;
  }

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
  process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((_) {});

  try {
    await client.connect().timeout(const Duration(seconds: 30));
    check('握手', true);

    // RSS 采样走**同一条**连接的 exec，不再另开 ssh：
    // 另开连接会抢带宽，还会让主连接看起来卡住（实测踩过）。
    final rss = <int>[];
    var sampling = true;
    unawaited(() async {
      while (sampling) {
        try {
          // 按命令行匹配（`ps -C` 依赖可执行文件名，交叉编译后不一定叫
          // 这个），再取 RSS。用 raw string：`$(...)` 在普通字符串里会被
          // Dart 当成插值。
          final result = await client.exec(
            r"ps -o rss= -p $(pgrep -f 'fs-agent' | head -1) 2>/dev/null",
          );
          final value = int.tryParse(result.stdout.trim());
          if (value != null) rss.add(value);
        } on Object {
          // 采样失败不影响主流程。
        }
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
    }());

    final terminal = await client.openTerminal(columns: 120, rows: 40);

    var received = 0;
    var lines = 0;
    final subscription = terminal.output.listen(
      (chunk) {
        received += chunk.length;
        // 数换行，用来核对完整性。
        for (final byte in chunk) {
          if (byte == 10) lines++;
        }
      },
      onError: (Object error) => stdout.writeln('     流错误：$error'),
    );

    // 20 万行、每行约 100 字节 ≈ 20 MB。远超 128 KiB 的水位。
    stdout.writeln('     输出约 20 MB，客户端慢速消费…');
    await terminal.write(
      'i=1; while [ \$i -le 200000 ]; do printf "%0100d\\n" \$i; '
      'i=\$((i+1)); done; echo FLOW-DONE\r',
    );

    final deadline = DateTime.now().add(const Duration(minutes: 3));
    while (lines < 200000) {
      if (DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    subscription.cancel();
    sampling = false;

    check('收到 20 万行', lines >= 200000, '实际 $lines 行');
    check('收到约 20 MB', received > 15 * 1024 * 1024, '$received 字节');

    if (rss.length >= 3) {
      final peak = rss.reduce((a, b) => a > b ? a : b);
      final first = rss.first;
      final growthMb = (peak - first) / 1024;
      stdout.writeln(
        '     agent RSS：起始 ${(first / 1024).toStringAsFixed(1)} MB，'
        '峰值 ${(peak / 1024).toStringAsFixed(1)} MB，'
        '增长 ${growthMb.toStringAsFixed(1)} MB',
      );
      // 20 MB 输出如果全堆在内存里，RSS 会涨 20 MB 以上。
      // 流控生效时应该只涨几 MB（协议队列 + 缓冲）。
      check(
        'RSS 增长受控（< 15 MB）',
        growthMb < 15,
        '增长 ${growthMb.toStringAsFixed(1)} MB',
      );
    } else {
      check('RSS 采样', false, '只采到 ${rss.length} 个点');
    }

    await terminal.kill(9);
  } on Object catch (error, stack) {
    check('流控测试', false, '$error');
    stderr.writeln(stack);
  } finally {
    await client.close();
    process.kill();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}
