/// 进程列表：还原 FinalShell 的进程表。
///
/// FinalShell 的主区域是一个进程表，列是：
///
/// ```text
/// PID      用户    内存    CPU    名称 | 命令行              位置
/// 2937702  root    9.2M    0.3    sshd|sshd: root@pts/0   /usr/sbin/sshd
/// ```
///
/// 数据直接读 `/proc`（见 procfs.dart），**不调用 `ps`、`getconf`**：
///   - CPU 时间：`/proc/<pid>/stat` 的 utime+stime，按两次采样的差值算当前占用
///     （`ps` 的 `%cpu` 是生命周期平均值，不是当前值）；
///   - 内存：stat 的 rss（页）× 页面大小（`sysconf(_SC_PAGESIZE)`）；
///   - 用户名：`/proc/<pid>/status` 的 uid，再查 `/etc/passwd`；
///   - 命令行：`/proc/<pid>/cmdline`；可执行文件：`/proc/<pid>/exe`。
///
/// 为了让一次采样不太贵：先只读每个进程的 stat（一次文件读），排序取前
/// `limit` 个之后，才补读用户名、命令行、可执行文件。
library;

import 'dart:async';
import 'dart:io';

import 'package:fs_protocol/fs_protocol.dart';

import 'procfs.dart';

export 'procfs.dart' show parseNulSeparated;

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

/// 采样阶段拿到的原始数据：只有排序需要的字段。
class _RawProcess {
  const _RawProcess({
    required this.pid,
    required this.comm,
    required this.memory,
    required this.cpu,
    required this.startTime,
  });

  final int pid;
  final String comm;
  final int memory;
  final double cpu;

  /// 启动时刻，用来判断 pid 有没有被复用（见 [_staticCache]）。
  final int startTime;
}

class ProcessService {
  ProcessService({this.maxEntries = 300, ProcFs? fs}) : fs = fs ?? ProcFs();

  /// 返回多少行。FinalShell 的分页能看更多，但一次推太多没意义。
  final int maxEntries;

  /// `/proc` 的入口（测试时可以指到临时目录）。
  final ProcFs fs;

  /// 上一次采样：pid → (utime+stime)。
  Map<int, int>? _previousTicks;
  DateTime? _previousAt;

  /// 每秒的时钟滴答数（`sysconf(_SC_CLK_TCK)`，通常 100）。
  int? _clockTicks;

  /// 一页的字节数（`sysconf(_SC_PAGESIZE)`，通常 4096）。
  int? _pageSize;

  Future<Object?> list(Object? params, RpcCall call) async {
    final map = params is Map
        ? params.cast<String, Object?>()
        : const <String, Object?>{};
    final sort = (map['sort'] as String?) ?? 'mem';
    final limit = (map['limit'] as num?)?.toInt() ?? maxEntries;

    if (Platform.isWindows) {
      return {'processes': const [], 'unsupported': 'Windows 上暂不支持进程表'};
    }

    final samples = _sample();
    return {
      'processes': [
        for (final entry in _rank(samples, sort: sort, limit: limit))
          entry.toJson(),
      ],
    };
  }

  /// 读一次进程表（已排序、已补全字段）。与协议解耦，便于测试。
  List<ProcessEntry> read({String sort = 'mem', int limit = 300}) =>
      _rank(_sample(), sort: sort, limit: limit);

  /// 排序、截断，再补上显示用的字段。
  List<ProcessEntry> _rank(
    List<_RawProcess> samples, {
    required String sort,
    required int limit,
  }) {
    // 按 CPU 排时，占用相同的再按内存排——否则第一次采样（CPU 全是 0）
    // 会把一堆内核线程排在前面，看起来像「进程表坏了」。
    samples.sort((a, b) {
      if (sort == 'cpu') {
        final byCpu = b.cpu.compareTo(a.cpu);
        if (byCpu != 0) return byCpu;
      }
      return b.memory.compareTo(a.memory);
    });
    final users = _users();
    return [for (final raw in samples.take(limit)) _decorate(raw, users)];
  }

  /// 读所有进程的 stat，算出内存与当前 CPU 占用。
  ///
  /// 直接建 `_RawProcess`，不再先攒一份元组列表再转换：进程多的机器上一轮
  /// 就是几百个临时对象 ×2，纯属给 GC 添堵。
  List<_RawProcess> _sample() {
    final now = DateTime.now();
    final pageSize = _pageSize ??= Libc.pageSize();
    final clockTicks = _clockTicks ??= Libc.clockTicks();

    final previous = _previousTicks;
    final elapsed = _previousAt == null
        ? 0.0
        : now.difference(_previousAt!).inMilliseconds / 1000.0;

    final ticks = <int, int>{};
    final samples = <_RawProcess>[];
    for (final pid in fs.listPids()) {
      final stat = fs.stat(pid);
      if (stat == null) continue; // 采样时刚好退出
      ticks[pid] = stat.cpuTicks;
      samples.add(
        _RawProcess(
          pid: pid,
          comm: stat.comm,
          memory: stat.rssPages * pageSize,
          cpu: _cpuPercent(
            previous?[pid],
            stat.cpuTicks,
            elapsed,
            clockTicks,
          ),
          startTime: stat.startTime,
        ),
      );
    }

    _previousTicks = ticks;
    _previousAt = now;
    return samples;
  }

  /// uid → 用户名。`/etc/passwd` 基本不变，读一次就够：早先每 2 秒重新
  /// 读一遍并 split 整份文件，是进程表这条路径上的固定分配。
  Map<int, String>? _usersCache;

  Map<int, String> _users() {
    final cached = _usersCache;
    if (cached != null) return cached;
    try {
      return _usersCache = parsePasswd(File('/etc/passwd').readAsStringSync());
    } on Object {
      return _usersCache = const {};
    }
  }

  /// 补上显示用的字段：用户名、`名称|命令行`、可执行文件。
  ///
  /// **不要把这些缓存起来。** 试过按 `pid + starttime` 缓存，节省了每轮
  /// 三次文件读，但 439 个进程的字符串要一直留在堆里，稳态从 20.4 MB 涨到
  /// 30.5 MB——实测出来的负优化。这里每轮新建、用完由 GC 回收更省。
  ProcessEntry _decorate(_RawProcess raw, Map<int, String> users) {
    final uid = fs.uid(raw.pid);
    final args = fs.cmdline(raw.pid).join(' ');
    return ProcessEntry(
      pid: raw.pid,
      user: uid == null ? '?' : (users[uid] ?? '$uid'),
      memory: raw.memory,
      cpu: raw.cpu,
      command: args.isEmpty
          ? raw.comm
          : (args == raw.comm ? raw.comm : '${raw.comm}|$args'),
      executable: _executable(raw.pid, args, raw.comm),
    );
  }

  /// `/proc/<pid>/exe` 的链接目标；读不到时退到命令行第一个词。
  String _executable(int pid, String args, String comm) {
    var path = fs.exe(pid);
    // 可执行文件被替换后，内核会在目标后面加 " (deleted)"。
    if (path != null && path.endsWith(' (deleted)')) {
      path = path.substring(0, path.length - ' (deleted)'.length);
    }
    if (path != null && path.isNotEmpty) return path;
    if (args.isNotEmpty) return args.split(' ').first;
    return comm;
  }

  /// 两次采样之间的 CPU 百分比（单核口径：占满一个核是 100）。
  ///
  /// 时钟滴答除以 CLK_TCK 才是秒；不除以它，结果会差 10 倍（CLK_TCK 通常 100）。
  static double _cpuPercent(
    int? previousTicks,
    int nowTicks,
    double seconds,
    int clockTicks,
  ) {
    if (previousTicks == null || seconds <= 0 || clockTicks <= 0) return 0;
    final delta = nowTicks - previousTicks;
    if (delta <= 0) return 0;
    return (delta / clockTicks) / seconds * 100;
  }

  Map<String, RpcHandler> handlers() => {
    Methods.processList: list,
    Methods.processDetail: detail,
  };

  /// 单个进程的详情：`{pid}` → `{pid, cmdline, cwd, exe, environ, environUnavailable}`。
  ///
  /// 直接读 `/proc/<pid>/`。环境变量只能读自己或（root 时）任何进程的；读不到时
  /// 返回 `environUnavailable: true`，而不是报错，让界面照样显示其余字段。
  Future<Object?> detail(Object? params, RpcCall call) async {
    final map = params is Map
        ? params.cast<String, Object?>()
        : const <String, Object?>{};
    final pid = (map['pid'] as num?)?.toInt();
    if (pid == null || pid <= 0) {
      throw const RpcError(RpcError.invalidParams, 'process.detail 需要正整数 pid');
    }
    if (Platform.isWindows) {
      return {'pid': pid, 'unsupported': 'Windows 上暂不支持进程详情'};
    }
    final base = '${fs.root}/$pid';
    if (!Directory(base).existsSync()) {
      throw RpcError(
        RpcError.applicationError,
        '进程 $pid 不存在',
        data: {'type': 'ProcessNotFound'},
      );
    }
    final cmdline = fs.cmdline(pid);
    final environBytes = _readBytes('$base/environ');
    return {
      'pid': pid,
      'cmdline': cmdline.isEmpty ? null : cmdline.join(' '),
      'cwd': _linkTarget('$base/cwd'),
      'exe': _linkTarget('$base/exe'),
      'environ': environBytes == null ? null : parseNulSeparated(environBytes),
      'environUnavailable': environBytes == null,
    };
  }

  static List<int>? _readBytes(String path) {
    try {
      return File(path).readAsBytesSync();
    } on Object {
      return null;
    }
  }

  static String? _linkTarget(String path) {
    try {
      return Link(path).targetSync();
    } on Object {
      return null;
    }
  }
}
