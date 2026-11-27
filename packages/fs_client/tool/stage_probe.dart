// 按应用的路径逐段计时：守护进程模式 + 采集器列表 + 订阅 + 首行。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  final host = args[0], agent = args[1];
  final sessionId = _hexId();

  final watch = Stopwatch()..start();
  void stage(String name) {
    print('  ${watch.elapsedMilliseconds.toString().padLeft(5)}ms  $name');
  }

  // 与 HostSession 一致：走 --session（守护进程）。
  final p = await Process.start('ssh', [
    '-T','-e','none','-o','BatchMode=no','-o','ConnectTimeout=25',
    host, '--', agent, '--session', sessionId,
  ]);
  final client = AgentClient(ChannelLink(
    input: p.stdout.cast<List<int>>(),
    write: (b) => p.stdin.add(b),
    close: () => p.kill(),
  ));
  p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((_) {});

  await client.connect();
  stage('连接 + 握手（守护进程起 bridge）');

  await Future<void>.delayed(const Duration(seconds: 2));
  stage('等 2 秒（模拟用户切到监控页时连接已就绪）');
  watch.reset();

  // 应用里的两个并行请求。
  final results = await Future.wait<Object>([
    client.collectors(),
    client.subscribeMetrics(intervalMs: 1000),
  ]);
  stage('collectors() + subscribeMetrics() 并行完成');

  final sub = results[1] as MetricSubscription;
  final first = await sub.rows.first;
  stage('首轮指标到达（${first.keys.length} 个采集器）');

  sub.cancel();
  await client.close();
  p.kill();
  exit(0);
}

String _hexId() {
  final random = Random.secure();
  return [for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
}
