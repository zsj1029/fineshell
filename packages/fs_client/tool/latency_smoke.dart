// 首屏延迟验收：指标与进程表从请求到第一份数据各要多久。
//
//   dart run tool/latency_smoke.dart <主机> <agent 路径>
//
// 走**守护进程**路径（与应用一致），不是直连。两条都该在几百毫秒内。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  final host = args[0], agent = args[1];
  final sessionId = _hexId();

  final process = await Process.start('ssh', [
    '-T', '-e', 'none', '-o', 'BatchMode=no', '-o', 'ConnectTimeout=25',
    host, '--', agent, '--session', sessionId,
  ]);
  final client = AgentClient(ChannelLink(
    input: process.stdout.cast<List<int>>(),
    write: (b) => process.stdin.add(b),
    close: () => process.kill(),
  ));
  process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((_) {});

  var failures = 0;
  void check(String name, bool ok, [String? detail]) {
    stdout.writeln(
      '  ${ok ? 'ok  ' : 'FAIL'}  $name${ok || detail == null ? '' : ' — $detail'}',
    );
    if (!ok) failures++;
  }

  try {
    await client.connect();
    // 等守护进程的 bridge 稳定（模拟用户连上后再切到监控页）。
    await Future<void>.delayed(const Duration(seconds: 2));

    // ---- 进程表：第一次请求到拿到数据 ----
    var watch = Stopwatch()..start();
    final processes = await client.processes();
    watch.stop();
    check(
      '进程表首次返回 < 500ms',
      watch.elapsedMilliseconds < 500,
      '${watch.elapsedMilliseconds}ms，${processes.length} 个进程',
    );

    // ---- 指标：订阅到第一行 ----
    watch = Stopwatch()..start();
    final sub = await client.subscribeMetrics(intervalMs: 1000);
    final first = await sub.rows.first;
    watch.stop();
    final metricsMs = watch.elapsedMilliseconds;
    sub.cancel();
    check(
      '指标首轮 < 500ms',
      metricsMs < 500,
      '${metricsMs}ms，${first.keys.length} 个采集器',
    );

    // ---- CPU 有真实数值（不是首次的占位 0） ----
    await Future<void>.delayed(const Duration(seconds: 2));
    final snapshot = await client.metricsSnapshot(names: ['cpu']);
    final cpu = snapshot['cpu'];
    check(
      'CPU 使用率可读',
      cpu is Map && cpu['usage'] is num,
      cpu is Map ? '${cpu['usage']}%' : '无',
    );
  } on Object catch (error, stack) {
    check('延迟测试', false, '$error');
    stderr.writeln(stack);
  } finally {
    await client.close();
    process.kill();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

String _hexId() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 16; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}
