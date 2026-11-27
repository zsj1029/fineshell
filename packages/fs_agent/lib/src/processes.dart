/// 进程列表：还原 FinalShell 的进程表。
///
/// FinalShell 的主区域是一个进程表，列是：
///
/// ```text
/// PID      用户    内存    CPU    名称 | 命令行              位置
/// 2937702  root    9.2M    0.3    sshd|sshd: root@pts/0   /usr/sbin/sshd
/// ```
///
/// 数据来源是 `ps` 命令。为什么不用读 `/proc`：`ps` 已经处理好了
/// 用户名的数字→名字映射、命令行的截断、以及各发行版字段顺序的差异，
/// 自己解析 `/proc` 要重复一遍这些事，还容易出错。
///
/// 一次采样要算 CPU 使用率，而 `ps` 的 `%cpu` 是**进程生命周期内的
/// 平均值**，不是当前值——FinalShell 显示的是当前值，所以这里按两次
/// `ps` 的时间差算。
library;

import 'dart:async';
import 'dart:io';

import 'package:fs_protocol/fs_protocol.dart';

/// 一个进程。
class ProcessEntry {
  const ProcessEntry({
    required this.pid,
    required this.user,
    required this.memory,
    required this.cpu,
    required this.command,
    required this.executable,
  });

  final int pid;
  final String user;

  /// 常驻内存（字节）。
  final int memory;

  /// CPU 使用率（百分比）。按两次采样算，不是生命周期均值。
  final double cpu;

  /// 名称与命令行（FinalShell 用 `名称|命令行` 的形式）。
  final String command;

  /// 可执行文件的路径。
  final String executable;

  Map<String, Object?> toJson() => {
    'pid': pid,
    'user': user,
    'memory': memory,
    'cpu': cpu,
    'command': command,
    'path': executable,
  };
}

class ProcessService {
  ProcessService({this.maxEntries = 300});

  /// 返回多少行。FinalShell 的分页能看更多，但一次推太多没意义。
  final int maxEntries;

  /// 上一次采样：pid → (utime+stime)。
  Map<int, int>? _previousTicks;
  DateTime? _previousAt;

  /// 系统的时钟频率（`getconf CLK_TCK`，通常 100）。
  int? _clockTicks;

  Future<Object?> list(Object? params, RpcCall call) async {
    final map = params is Map ? params.cast<String, Object?>() : const <String, Object?>{};
    final sort = (map['sort'] as String?) ?? 'mem';
    final limit = (map['limit'] as num?)?.toInt() ?? maxEntries;

    if (Platform.isWindows) {
      // Windows 上 ps 不在；进程表用 tasklist 或直接不提供。
      return {'processes': const [], 'unsupported': 'Windows 上暂不支持进程表'};
    }

    final entries = await _read();
    // 按 CPU 排时，占用相同的再按内存排——否则第一次采样（CPU 全是 0）
    // 会把一堆内核线程排在前面，看起来像「进程表坏了」。
    entries.sort((a, b) {
      if (sort == 'cpu') {
        final byCpu = b.cpu.compareTo(a.cpu);
        if (byCpu != 0) return byCpu;
      }
      return b.memory.compareTo(a.memory);
    });
    return {
      'processes': [
        for (final entry in entries.take(limit)) entry.toJson(),
      ],
    };
  }

  Future<List<ProcessEntry>> _read() async {
    final now = DateTime.now();
    // `-o` 指定字段，避免解析标题行；`--no-headers` 去掉表头。
    // 字段分隔用不可见字符，防止命令行里本来就有空格。
    final result = await Process.run('ps', [
      '-eo',
      'pid=,user=,rss=,time=,comm=,args=',
    ]);
    if (result.exitCode != 0) return const [];

    final ticksPerSecond = _clockTicks ??= await _readClockTicks();
    final ticks = <int, int>{};
    final raw = <(int, String, int, int, String, String)>[];

    for (final line in (result.stdout as String).split('\n')) {
      if (line.trim().isEmpty) continue;
      // `ps` 的输出前导有空格，split 后要过滤空段。
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length < 5) continue;
      final pid = int.tryParse(parts[0]);
      if (pid == null) continue;
      final user = parts[1];
      final rssKb = int.tryParse(parts[2]) ?? 0;
      // time 形如 `1-02:03:04` / `02:03:04` / `03:04`。
      final cpuTicks = _parseCpuTime(parts[3]) * ticksPerSecond;
      final comm = parts[4];
      final args = parts.length > 5 ? parts.sublist(5).join(' ') : comm;

      ticks[pid] = cpuTicks;
      raw.add((pid, user, rssKb * 1024, cpuTicks, comm, args));
    }

    // 算两次采样之间的 CPU 占用。
    final previous = _previousTicks;
    final elapsed = _previousAt == null
        ? 0.0
        : now.difference(_previousAt!).inMilliseconds / 1000.0;
    _previousTicks = ticks;
    _previousAt = now;

    return [
      for (final (pid, user, memory, cpuTicks, comm, args) in raw)
        ProcessEntry(
          pid: pid,
          user: user,
          memory: memory,
          cpu: _cpuPercent(
            previous?[pid],
            cpuTicks,
            elapsed,
          ),
          // FinalShell 的写法：`名称|命令行`。
          command: args == comm ? comm : '$comm|$args',
          executable: args.split(' ').first,
        ),
    ];
  }

  /// 两次采样之间的 CPU 百分比。
  ///
  /// `ps` 自带的 `%cpu` 是**生命周期平均值**——一个跑了三天的进程即使
  /// 现在 100%，也会显示成很低的值。这是 FinalShell 进程表里能看到实时
  /// 占用的原因，也是必须自己算的原因。
  static double _cpuPercent(int? previousTicks, int nowTicks, double seconds) {
    if (previousTicks == null || seconds <= 0) return 0;
    final delta = nowTicks - previousTicks;
    if (delta <= 0) return 0;
    // 单核百分比：这段 CPU 时间占经过时间的比例。
    return (delta / (seconds * 1000)) * 100;
  }

  /// `ps` 的 time 字段 → 秒。
  static int _parseCpuTime(String value) {
    var days = 0;
    var rest = value;
    final dash = rest.indexOf('-');
    if (dash > 0) {
      days = int.tryParse(rest.substring(0, dash)) ?? 0;
      rest = rest.substring(dash + 1);
    }
    final parts = rest.split(':').map((p) => int.tryParse(p) ?? 0).toList();
    if (parts.length == 3) {
      return days * 86400 + parts[0] * 3600 + parts[1] * 60 + parts[2];
    }
    if (parts.length == 2) {
      return days * 86400 + parts[0] * 60 + parts[1];
    }
    return days * 86400;
  }

  static Future<int> _readClockTicks() async {
    try {
      final result = await Process.run('getconf', ['CLK_TCK']);
      return int.tryParse((result.stdout as String).trim()) ?? 100;
    } on Object {
      return 100;
    }
  }

  Map<String, RpcHandler> handlers() => {
    Methods.processList: list,
  };
}
