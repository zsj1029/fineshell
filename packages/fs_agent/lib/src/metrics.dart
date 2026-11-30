/// 指标服务：把采集器的结果持续推给客户端。
///
/// 用流而不是「客户端每隔一秒问一次」：
///
/// - 请求-答复的往返开销（尤其经 ssh）会让高频率采样变得昂贵；
/// - 指标丢一轮不致命；客户端断线期间直接不采（见 [isLinked]），
///   重连后从新样本开始，不补历史。
library;

import 'dart:async';
import 'dart:convert';

import 'package:fs_protocol/fs_protocol.dart';

import 'collectors.dart';

class MetricsService {
  MetricsService({
    required this.peer,
    required this.streams,
    this.registry,
    this.isLinked,
  });

  final RpcPeer peer;
  final Streams streams;

  /// 传输通不通；不通时本轮不采。
  ///
  /// 指标是持续推送的：断线期间照采，样本会全堆进通道的未确认队列，重连
  /// 后还要整段重放。指标不需要补历史，断线时跳过最省事——顺带也省掉了
  /// 每秒 fork 一个 `df` 的采集开销。
  final bool Function()? isLinked;

  bool get linked => isLinked?.call() ?? true;

  /// 默认用全部内置采集器。
  final CollectorRegistry? registry;

  late final CollectorRegistry _registry = registry ?? CollectorRegistry();

  final Map<int, Timer> _timers = {};

  /// 列出采集器与可用性。
  Future<Object?> collectors(Object? params, RpcCall call) async {
    final availability = await _registry.probeAll();
    return {
      'collectors': [
        for (final collector in _registry.collectors)
          {
            'name': collector.name,
            'intervalMs': collector.interval.inMilliseconds,
            'needs': collector.needs.name,
            'available':
                availability[collector.name]?.toJson() ?? const {'ok': true},
          },
      ],
    };
  }

  /// 订阅：按 [intervalMs] 持续把结果推进流里。
  Future<Object?> subscribe(Object? params, RpcCall call) async {
    final map = params is Map
        ? params.cast<String, Object?>()
        : const <String, Object?>{};
    final names = (map['names'] as List?)?.whereType<String>().toSet();
    final rollup = map['rollup'] as bool? ?? false;
    final intervalMs = (map['intervalMs'] as num?)?.toInt();

    // 探测一次，把不可用的采集器剔掉——否则每轮都白 probe 一次。
    // 探测是并行的，总耗时不超过最慢那个。
    final host = HostProbe.current();
    final probed = await Future.wait([
      for (final collector in _registry.collectors)
        if (names == null || names.contains(collector.name))
          () async {
            try {
              return (collector, await collector.probe(host));
            } on Object {
              return (collector, Availability.unavailable('探测失败'));
            }
          }(),
    ]);
    final selected = [
      for (final (collector, availability) in probed)
        if (availability.ok) collector,
    ];
    if (selected.isEmpty) {
      if (rollup) {
        // 一次性快照（列表页看当前值）：没有可用采集器时返回空对象，
        // **不是报错**。Windows 上没有采集器是正常状态，不该让面板失败。
        return {'streamId': 0, 'empty': true};
      }
      throw RpcError(
        RpcError.applicationError,
        '没有可用的采集器',
        data: {
          'type': 'noCollector',
          // 把原因带上：界面要显示「需要 root」而不是笼统的「没有可用的采集器」。
          'reasons': {
            for (final (collector, availability) in probed)
              collector.name: availability.reason,
          },
        },
      );
    }

    final stream = streams.open('metrics');
    final period = Duration(
      milliseconds:
          (intervalMs ??
                  selected.map((c) => c.interval.inMilliseconds).reduce(_min))
              .clamp(200, 60000),
    );

    // [rollup] 为真时只采一次（列表页看当前值），否则持续推。
    if (rollup) {
      final sample = await _collect(selected);
      stream.addText(jsonEncode(sample));
      stream.addText('\n');
      stream.close();
      return {'streamId': stream.id};
    }

    var running = false;
    Future<void> tick() async {
      // 上一轮还没跑完就跳过：慢采集器不该把队列越堆越长。
      if (running) return;
      // 断线期间不采：产出的样本只会堆在未确认队列里，重连后也没人要。
      if (!linked) return;
      running = true;
      try {
        final sample = await _collect(selected);
        stream.addText(jsonEncode(sample));
        stream.addText('\n');
      } on Object {
        // 一轮失败不影响后续。
      } finally {
        running = false;
      }
    }

    // **立刻采一轮，再挂定时器**。`Timer.periodic` 第一次触发要等满一个
    // 周期，先空等 1 秒——用户看到的是空白面板。这是「监控要 3 秒才出
    // 数据」的一半原因。
    unawaited(tick());
    final timer = Timer.periodic(period, (_) => tick());
    _timers[stream.id] = timer;

    // 客户端取消或连接断开时停掉。
    unawaited(
      stream.done.then((_) {
        _timers.remove(stream.id)?.cancel();
      }),
    );

    return {'streamId': stream.id, 'intervalMs': period.inMilliseconds};
  }

  /// 采一轮。
  ///
  /// **并行跑**，不是串行：每个采集器都要读文件或跑命令（CPU 和网络各
  /// 读一次 `/proc`，磁盘要 fork 一个 `df`），串行时耗时相加，并行只花
  /// 最慢那个的时间。磁盘的 `df` 是这里面最慢的，串行时它是主要延迟。
  Future<Map<String, Object?>> _collect(List<Collector> collectors) async {
    final host = HostProbe.current();
    final entries = await Future.wait([
      for (final collector in collectors) _sampleOne(collector, host),
    ]);
    return {
      for (final entry in entries)
        if (entry != null) entry.key: entry.value,
    };
  }

  /// 采一个；不可用或出错时返回 null。
  static Future<MapEntry<String, Object?>?> _sampleOne(
    Collector collector,
    HostProbe host,
  ) async {
    try {
      final available = await collector.probe(host);
      if (!available.ok) return null;
      return MapEntry(collector.name, await collector.sample());
    } on Object {
      // 单个失败不拖垮整轮。
      return null;
    }
  }

  /// 收尾：停掉所有定时器。
  void shutdown() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
  }

  Map<String, RpcHandler> handlers() => {
    Methods.metricsCollectors: collectors,
    Methods.metricsSubscribe: subscribe,
  };

  static int _min(int a, int b) => a < b ? a : b;
}
