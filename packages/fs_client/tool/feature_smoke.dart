// 在真机上验证监控与文件传输。
//
//   dart run tool/feature_smoke.dart <主机> <agent 路径>
//
// 覆盖：采集器列表与可用性、指标快照、持续订阅、分块上传下载、递归遍历。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/feature_smoke.dart <主机> <agent 路径>');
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
    final hello = await client.connect().timeout(const Duration(seconds: 30));
    check('握手', true, 'agent=${hello.agent}');

    // ---- 采集器 ----
    final collectors = await client.collectors();
    check('列出采集器', collectors.isNotEmpty,
        collectors.map((c) => c.name).join(', '));

    final available = [
      for (final collector in collectors)
        if (collector.available) collector,
    ];
    check('有可用的采集器', available.isNotEmpty,
        '可用：${available.map((c) => c.name).join(", ")}');

    final missing = [
      for (final collector in collectors)
        if (!collector.available) collector,
    ];
    var explained = 0;
    for (final collector in missing) {
      if ((collector.reason ?? '').isNotEmpty) explained++;
    }
    check('不可用的采集器都说明了原因', explained == missing.length,
        '${missing.length - explained} 个没说明');

    // ---- 快照 ----
    final snapshot = await client.metricsSnapshot();
    check('一次性快照', snapshot.isNotEmpty, snapshot.keys.join(', '));
    if (snapshot['cpu'] case final Map cpu) {
      final usage = cpu['usage'] as num?;
      check('CPU 使用率在 0..100', usage != null && usage >= 0 && usage <= 100,
          '$usage%');
      check('报了核数', (cpu['cores'] as num?) != null, '${cpu['cores']}');
    }
    if (snapshot['memory'] case final Map memory) {
      final total = memory['total'] as num?;
      final used = memory['used'] as num?;
      check('内存总量与已用合理',
          total != null && total > 0 && used != null && used <= total,
          '${used}/${total}');
    }

    // ---- 持续订阅 ----
    final subscription = await client.subscribeMetrics(
      names: ['cpu', 'memory'],
      intervalMs: 300,
    );
    final rows = <Map<String, Object?>>[];
    final enough = Completer<void>();
    subscription.rows.listen(
      (row) {
        rows.add(row);
        if (rows.length >= 3 && !enough.isCompleted) enough.complete();
      },
      onError: (Object _) {
        if (!enough.isCompleted) enough.complete();
      },
    );
    await enough.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {},
    );
    subscription.cancel();
    check('持续订阅收到 ≥3 轮', rows.length >= 3, '收到 ${rows.length} 轮');
    if (rows.isNotEmpty) {
      final first = rows.first;
      check('每轮都带数据', first.isNotEmpty,
          first.keys.join(', '));
    }

    // ---- 文件传输 ----
    final home = client.home ?? '/tmp';
    final base = client.paths.join(home, '.fs-feature-${DateTime.now().microsecondsSinceEpoch}');
    await client.makeDirectory(base);
    check('建临时目录', true, base);

    // 3 MB，非重复内容。
    final payload = Uint8List.fromList(
      List.generate(3 * 1024 * 1024, (i) => (i * 7 + i ~/ 1021) & 0xFF),
    );
    final target = client.paths.join(base, 'big.bin');
    final uploadProgress = <int>[];
    await client.upload(
      target,
      Stream.value(payload),
      size: payload.length,
      onProgress: (sent, _) => uploadProgress.add(sent),
    );
    check('分块上传 3 MB', uploadProgress.isNotEmpty && uploadProgress.last == payload.length,
        '进度回调 ${uploadProgress.length} 次');

    final back = await client.readStream(target);
    check('分块读回一致', _same(back, payload), '${back.length} 字节');

    // 遍历
    final seen = <String>[];
    await client.walk(base, (entry) => seen.add(entry.name));
    check('递归遍历', seen.contains('big.bin'), '看到 ${seen.length} 项');

    // 清理
    await client.delete(base, recursive: true);
    var gone = false;
    try {
      await client.stat(base);
    } on FileNotFoundFailure {
      gone = true;
    }
    check('清理临时目录', gone, base);
  } on Object catch (error, stack) {
    check('功能测试', false, '$error');
    stderr.writeln(stack);
  } finally {
    await client.close();
    process.kill();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
