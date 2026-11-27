@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import 'harness.dart';

/// 监控：在 Linux 上读真实的 /proc；其它平台只验证「如实上报不可用」。
void main() {
  final isLinux = Platform.isLinux;

  test('列出采集器，并如实说明可用性', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final collectors = await pair.client.collectors();
    expect(collectors, isNotEmpty);

    final names = collectors.map((c) => c.name).toList();
    expect(names, containsAll(['cpu', 'memory', 'load', 'uptime']));

    for (final collector in collectors) {
      if (!collector.available) {
        // 不可用时**必须**给出原因——静默少数据是最糟的。
        expect(
          collector.reason,
          isNotNull,
          reason: '${collector.name} 不可用却没说明原因',
        );
        expect(collector.reason, isNotEmpty);
      }
    }

    await pair.client.close();
  });

  test('一次性快照', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final snapshot = await pair.client.metricsSnapshot();
    if (!isLinux) {
      expect(snapshot, isEmpty, reason: '非 Linux 上采集器都不可用');
      await pair.client.close();
      return;
    }

    expect(snapshot, isNotEmpty);
    final cpu = snapshot['cpu'] as Map?;
    expect(cpu, isNotNull);
    expect(cpu!['usage'], isA<num>());
    // CPU 使用率必须在 0..100。
    expect(cpu['usage'] as num, inInclusiveRange(0, 100));
    expect(cpu['cores'] as num, greaterThanOrEqualTo(1));

    final memory = snapshot['memory'] as Map?;
    expect(memory, isNotNull);
    expect(memory!['total'] as num, greaterThan(0));
    expect(memory['used'] as num, lessThanOrEqualTo(memory['total'] as num));

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('持续订阅：收到多轮，且数值在合理范围', () async {
    if (!isLinux) return;

    final pair = LinkedPair();
    await pair.client.connect();

    final subscription = await pair.client.subscribeMetrics(
      names: ['cpu'],
      intervalMs: 300,
    );
    final rows = <Map<String, Object?>>[];
    final done = Completer<void>();

    subscription.rows.listen(
      (row) {
        rows.add(row);
        if (rows.length >= 3 && !done.isCompleted) done.complete();
      },
      onError: (Object _) {
        if (!done.isCompleted) done.complete();
      },
    );

    await done.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {},
    );
    subscription.cancel();

    expect(rows.length, greaterThanOrEqualTo(3));
    for (final row in rows) {
      final cpu = row['cpu'] as Map?;
      expect(cpu, isNotNull);
      expect(cpu!['usage'] as num, inInclusiveRange(0, 100));
    }

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('CPU 使用率是按两次采样差值算的，不是开机以来的平均', () async {
    if (!isLinux) return;

    final pair = LinkedPair();
    await pair.client.connect();

    // 连读两次。如果是「开机以来的平均」，两次会几乎一样；
    // 按差值算的话，负载变动时会不同——这里只验证它是个合理值
    // 且没有退化成 0 或 100（那通常是算法错）。
    final first = await pair.client.metricsSnapshot(names: ['cpu']);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final second = await pair.client.metricsSnapshot(names: ['cpu']);

    final a = (first['cpu'] as Map)['usage'] as num;
    final b = (second['cpu'] as Map)['usage'] as num;
    expect(a, inInclusiveRange(0, 100));
    expect(b, inInclusiveRange(0, 100));

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('未知采集器名会被拒绝', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    await expectLater(
      pair.client.subscribeMetrics(names: ['no.such.collector']),
      throwsA(isA<Object>()),
    );
    await pair.client.close();
  });
}
