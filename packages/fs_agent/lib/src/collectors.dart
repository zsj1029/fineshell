/// 采集器的接口与注册表。
///
/// BaoCode 没有监控模块（它是 IDE/聊天客户端），所以这套是全新的。设计
/// 取向参考了 `/proc` 与 `sysstat` 的用法，而不是某个现成实现。
///
/// ## 为什么采集器要插件化
///
/// 运维看到的指标随机器而变：普通云主机要看 CPU/内存/磁盘/网络；装了
/// Docker 的要看容器；装了 Ceph 的要看 OSD。把采集做成注册表，加一种
/// 指标只要加一个文件，不用改协议、不用改客户端——客户端按 schema 泛化
/// 渲染。
///
/// ## 权限按采集器声明
///
/// 用户级 agent 读得到 `/proc/stat`，读不到 SMART。所以每个采集器声明
/// 自己需要什么，探测时如实上报「缺什么」，界面把它置灰并说明原因，
/// 而不是静默少数据。
library;

import 'dart:async';
import 'dart:io';

import 'procfs.dart';

/// 采集器需要的权限。
enum Privilege {
  /// 普通用户即可。
  user,

  /// 需要 root（或对应的 capability）。
  root,

  /// 需要属于某个组（`docker`、`systemd-journal`…）。
  group,
}

/// 探测结果：能不能采、缺什么。
class Availability {
  const Availability.available() : ok = true, reason = null;

  const Availability.unavailable(String this.reason) : ok = false;

  final bool ok;

  /// 不可用的原因，给用户看（「需要 root」而不是一个布尔值）。
  final String? reason;

  Map<String, Object?> toJson() =>
      ok ? {'ok': true} : {'ok': false, 'reason': reason};
}

/// 一次采样的结果：一组指标名 → 数值。
typedef Sample = Map<String, num>;

/// 采集器。
abstract interface class Collector {
  /// 唯一的名字（`cpu`、`disk.smart`）。
  String get name;

  /// 默认采样间隔。
  Duration get interval;

  /// 需要什么权限。
  Privilege get needs;

  /// 在 [host] 上能不能采。
  Future<Availability> probe(HostProbe host);

  /// 采一次。
  Future<Sample> sample();
}

/// 探测一个采集器能不能用时要问的问题。
class HostProbe {
  const HostProbe({required this.isRoot, required this.uid});

  final bool isRoot;
  final int uid;

  /// 命令在不在（找 PATH）。
  bool hasCommand(String name) {
    final path = Platform.environment['PATH'] ?? '';
    final separator = Platform.isWindows ? ';' : ':';
    for (final dir in path.split(separator)) {
      if (dir.isEmpty) continue;
      final candidate = '$dir${Platform.pathSeparator}$name';
      if (File(candidate).existsSync()) return true;
      // Windows 上命令带 .exe。
      if (Platform.isWindows && File('$candidate.exe').existsSync())
        return true;
    }
    return false;
  }

  /// 能不能读某个文件（`/proc/stat` 这类）。
  bool canRead(String path) {
    try {
      File(path).openSync().closeSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// 当前用户是否属于 [group]（Linux 的 `/etc/group`）。
  bool inGroup(String group) {
    if (Platform.isWindows) return false;
    try {
      for (final line in File('/etc/group').readAsLinesSync()) {
        final parts = line.split(':');
        if (parts.length < 4 || parts[0] != group) continue;
        final users = parts[3].split(',');
        return users.contains(Platform.environment['USER'] ?? '');
      }
    } on FileSystemException {
      // 读不到就当不在。
    }
    return false;
  }

  /// 构造当前进程的探测上下文。
  static HostProbe current() {
    if (Platform.isWindows) {
      return const HostProbe(isRoot: false, uid: -1);
    }
    // 直接读 /proc/self/status，不调用 `id -u`。
    final uid = ProcFs().selfUid() ?? -1;
    return HostProbe(isRoot: uid == 0, uid: uid);
  }
}

/// 采集器的注册表。
class CollectorRegistry {
  CollectorRegistry([List<Collector>? collectors])
    : collectors = collectors ?? defaultCollectors();

  final List<Collector> collectors;

  /// 各采集器在本机的可用性。
  /// 探测全部采集器。**并行**——串行时 6 个采集器各查一次 PATH / 读一次
  /// `/proc`，累积起来是几十毫秒；并行只花最慢那个的时间。
  Future<Map<String, Availability>> probeAll() async {
    final host = HostProbe.current();
    final entries = await Future.wait([
      for (final collector in collectors) _probeOne(collector, host),
    ]);
    return {for (final entry in entries) entry.key: entry.value};
  }

  static Future<MapEntry<String, Availability>> _probeOne(
    Collector collector,
    HostProbe host,
  ) async {
    try {
      return MapEntry(collector.name, await collector.probe(host));
    } on Object catch (error) {
      return MapEntry(collector.name, Availability.unavailable('探测失败：$error'));
    }
  }

  /// 采一轮：把可用采集器的结果合并成一份。
  Future<Map<String, Object?>> collectOnce() async {
    final host = HostProbe.current();
    final result = <String, Object?>{};
    for (final collector in collectors) {
      try {
        final available = await collector.probe(host);
        if (!available.ok) continue;
        result[collector.name] = await collector.sample();
      } on Object {
        // 一个采集器失败不该拖垮整轮。
      }
    }
    return result;
  }
}

/// 默认的采集器集合。
///
/// 先只做用户级就能拿到的那些——它们在绝大多数 Linux 上都可用，也是运维
/// 最常看的。
List<Collector> defaultCollectors() => [
  CpuCollector(),
  MemoryCollector(),
  LoadCollector(),
  DiskUsageCollector(),
  NetworkCollector(),
  UptimeCollector(),
];

// ======================= 下面各采集器 =======================

/// CPU：读 `/proc/stat` 算两次采样之间的使用率。
class CpuCollector implements Collector {
  @override
  String get name => 'cpu';

  @override
  Duration get interval => const Duration(seconds: 1);

  @override
  Privilege get needs => Privilege.user;

  @override
  Future<Availability> probe(HostProbe host) async {
    if (Platform.isWindows) {
      return const Availability.unavailable('Windows 上暂不支持');
    }
    return host.canRead('/proc/stat')
        ? const Availability.available()
        : const Availability.unavailable('读不到 /proc/stat');
  }

  /// 上一次的读数。差值跟它算，而不是在内部 sleep 一次再读。
  ///
  /// 早先在 `sample()` 里睡 500 ms 再读第二次——每轮白多花半秒，还和
  /// 订阅间隔重复。记住上次读数就没这个开销。
  _CpuTimes? _previous;

  @override
  Future<Sample> sample() async {
    final current = _read();
    final previous = _previous;
    _previous = current;

    // 使用率必须按两次采样之间的差值算；单次读到的只是开机以来的累计值，
    // 拿它当使用率是整个面板最常见的错误。
    if (previous == null) {
      // 第一轮没有基线：用开机以来的平均值兜底，免得面板一开始是 0。
      final total = current.total;
      if (total <= 0) return {'usage': 0, 'cores': _cores};
      return {
        'usage': ((total - current.idle) / total * 100).clamp(0, 100),
        'cores': _cores,
      };
    }

    final total = current.total - previous.total;
    if (total <= 0) return {'usage': 0, 'cores': _cores};
    final idle = current.idle - previous.idle;
    return {
      'usage': ((total - idle) / total * 100).clamp(0, 100),
      'cores': _cores,
      if (current.iowait >= 0)
        'iowait': ((current.iowait - previous.iowait) / total * 100).clamp(
          0,
          100,
        ),
    };
  }

  _CpuTimes _read() {
    final lines = File('/proc/stat').readAsLinesSync();
    // 第一行 `cpu  user nice system idle iowait irq softirq steal ...`
    final parts = lines.first.split(RegExp(r'\s+')).skip(1).toList();
    int at(int index) =>
        index < parts.length ? int.tryParse(parts[index]) ?? 0 : 0;
    final user = at(0), nice = at(1), system = at(2);
    final idle = at(3), iowait = at(4), irq = at(5), softirq = at(6);
    return _CpuTimes(
      total: user + nice + system + idle + iowait + irq + softirq,
      idle: idle + iowait,
      iowait: iowait,
    );
  }

  /// 逻辑核心数。**只读一次**：核心数在进程生命周期内不会变，而早先
  /// 每轮都重新读一遍 `/proc/stat`——`_read()` 已经读过一次，这是第二次。
  int? _cachedCores;

  int get _cores => _cachedCores ??= _countCores();

  int _countCores() {
    try {
      return countCores(File('/proc/stat').readAsLinesSync());
    } on FileSystemException {
      return 1;
    }
  }
}

/// 从 `/proc/stat` 的行里数逻辑核心。
///
/// 只数 `cpu0`、`cpu1`… 这些**逐核**行；汇总行是 `cpu  user nice …`
/// （`cpu` 后直接空白），不是核心。用 `\d+\s` 限定，顺带避开将来可能
/// 出现的 `cpu_idle` 之类扩展行。
int countCores(List<String> statLines) {
  var count = 0;
  for (final line in statLines) {
    if (_coreLine.hasMatch(line)) count++;
  }
  return count;
}

final RegExp _coreLine = RegExp(r'^cpu\d+\s');

class _CpuTimes {
  const _CpuTimes({
    required this.total,
    required this.idle,
    required this.iowait,
  });

  final int total;
  final int idle;
  final int iowait;
}

/// 内存：`/proc/meminfo`。
class MemoryCollector implements Collector {
  @override
  String get name => 'memory';

  @override
  Duration get interval => const Duration(seconds: 2);

  @override
  Privilege get needs => Privilege.user;

  @override
  Future<Availability> probe(HostProbe host) async {
    if (Platform.isWindows) {
      return const Availability.unavailable('Windows 上暂不支持');
    }
    return host.canRead('/proc/meminfo')
        ? const Availability.available()
        : const Availability.unavailable('读不到 /proc/meminfo');
  }

  @override
  Future<Sample> sample() async {
    final values = <String, int>{};
    for (final line in File('/proc/meminfo').readAsLinesSync()) {
      final match = RegExp(r'^(\w+):\s+(\d+)').firstMatch(line);
      if (match != null) {
        values[match.group(1)!] = int.parse(match.group(2)!);
      }
    }
    final total = values['MemTotal'] ?? 0;
    final available = values['MemAvailable'] ?? values['MemFree'] ?? 0;
    final used = total - available;
    return {
      'total': total * 1024,
      'used': used * 1024,
      'available': available * 1024,
      if (total > 0) 'percent': (used / total * 100).clamp(0, 100),
      if (values['SwapTotal'] case final swap? when swap > 0) ...{
        'swapTotal': swap * 1024,
        'swapUsed': (swap - (values['SwapFree'] ?? 0)) * 1024,
        'swapPercent': ((swap - (values['SwapFree'] ?? 0)) / swap * 100).clamp(
          0,
          100,
        ),
      },
    };
  }
}

/// 负载：`/proc/loadavg`。
class LoadCollector implements Collector {
  @override
  String get name => 'load';

  @override
  Duration get interval => const Duration(seconds: 5);

  @override
  Privilege get needs => Privilege.user;

  @override
  Future<Availability> probe(HostProbe host) async {
    if (Platform.isWindows) {
      return const Availability.unavailable('Windows 上暂不支持');
    }
    return host.canRead('/proc/loadavg')
        ? const Availability.available()
        : const Availability.unavailable('读不到 /proc/loadavg');
  }

  @override
  Future<Sample> sample() async {
    final parts = File('/proc/loadavg').readAsStringSync().split(' ');
    return {
      'load1': double.tryParse(parts[0]) ?? 0,
      'load5': parts.length > 1 ? double.tryParse(parts[1]) ?? 0 : 0,
      'load15': parts.length > 2 ? double.tryParse(parts[2]) ?? 0 : 0,
    };
  }
}

/// 磁盘占用：每个挂载点的使用率。
class DiskUsageCollector implements Collector {
  @override
  String get name => 'disk.usage';

  @override
  Duration get interval => const Duration(seconds: 30);

  @override
  Privilege get needs => Privilege.user;

  @override
  Future<Availability> probe(HostProbe host) async {
    if (Platform.isWindows) {
      return const Availability.unavailable('Windows 上暂不支持');
    }
    return host.canRead('/proc/self/mounts')
        ? const Availability.available()
        : const Availability.unavailable('读不到 /proc/self/mounts');
  }

  /// 使用率来自 `/proc/self/mounts` + `statvfs(2)`，不调用 `df`。
  ///
  /// 跳过伪文件系统（内存文件系统、容器联合挂载、内核接口）：它们的
  /// 「使用率」对运维没有意义，而且容器挂载会让界面一片重复。
  ///
  /// 每项同时给出**真实容量**（`avail_<挂载点>` / `size_<挂载点>` 字节）：
  /// statvfs 一次就读到了，界面要的「可用/大小」不必再跑一次 `df`。
  @override
  Future<Sample> sample() async {
    final String text;
    try {
      text = File('/proc/self/mounts').readAsStringSync();
    } on Object {
      return {};
    }
    final sample = <String, num>{};
    final seen = <String>{};
    for (final mount in parseMounts(text)) {
      if (_isPseudoFileSystem(mount.fileSystem)) continue;
      if (_isNoiseMount(mount.mountPoint)) continue;
      // 同一设备挂多次（bind mount）只报一次。
      if (!seen.add('${mount.device}:${mount.mountPoint}')) continue;
      final vfs = Libc.statvfs(mount.mountPoint);
      if (vfs == null) continue; // 没有权限或挂载已消失
      // 键名带上挂载点，界面按它分组。
      sample['used_${mount.mountPoint}'] = diskPercent(
        total: vfs.total,
        free: vfs.free,
        available: vfs.available,
      );
      // 真实容量：可用 / 总量（字节）。和 `df` 的口径一致。
      sample['avail_${mount.mountPoint}'] = vfs.available;
      sample['size_${mount.mountPoint}'] = vfs.total;
    }
    return sample;
  }

  /// 伪文件系统：`df` 里也会被排除，这里显式列出来。
  static bool _isPseudoFileSystem(String type) => isPseudoFileSystem(type);

  /// 是不是噪音挂载点。
  static bool _isNoiseMount(String mount) => isNoiseMount(mount);
}

/// 伪文件系统：`df` 里也会被排除，这里显式列出来。
///
/// **必须排除 tmpfs / devtmpfs 等**：它们的大小是内存分页，会显示成
/// `/dev 460M/460M`、`/run 96M/96M` 这种满盘假象，把真正的磁盘挤下去。
bool isPseudoFileSystem(String type) => const {
  'tmpfs',
  'devtmpfs',
  'squashfs',
  'overlay',
  'nsfs',
  'proc',
  'sysfs',
  'cgroup',
  'cgroup2',
  'devpts',
  'mqueue',
  'hugetlbfs',
  'debugfs',
  'tracefs',
  'securityfs',
  'pstore',
  'configfs',
  'fusectl',
  'autofs',
  'binfmt_misc',
  'rpc_pipefs',
  'selinuxfs',
  'efivarfs',
  'ramfs',
  'bpf',
}.contains(type);

/// 是不是噪音挂载点：容器 / snap 的分层挂载，数量多、对运维没意义。
bool isNoiseMount(String mount) {
  const prefixes = [
    '/snap/',
    '/var/lib/docker/',
    '/var/lib/containerd/',
    '/var/lib/kubelet/',
    '/run/containerd/',
  ];
  for (final prefix in prefixes) {
    if (mount.startsWith(prefix)) return true;
  }
  return false;
}

/// 网络：`/proc/net/dev` 的累计字节数；使用率要两次采样相减。
class NetworkCollector implements Collector {
  @override
  String get name => 'network';

  @override
  Duration get interval => const Duration(seconds: 1);

  @override
  Privilege get needs => Privilege.user;

  @override
  Future<Availability> probe(HostProbe host) async {
    if (Platform.isWindows) {
      return const Availability.unavailable('Windows 上暂不支持');
    }
    return host.canRead('/proc/net/dev')
        ? const Availability.available()
        : const Availability.unavailable('读不到 /proc/net/dev');
  }

  /// 上一次的读数与时间。差值靠它算，不内部 sleep。
  Map<String, (int, int)>? _previous;
  DateTime? _previousAt;

  @override
  Future<Sample> sample() async {
    final current = _read();
    final now = DateTime.now();
    final previous = _previous;
    final previousAt = _previousAt;
    _previous = current;
    _previousAt = now;

    // 第一次没有基线：只能报 0。按真实经过时间换算，而不是写死倍数。
    final seconds = previousAt == null
        ? 0.0
        : now.difference(previousAt).inMilliseconds / 1000.0;

    final sample = <String, num>{};
    var rx = 0.0;
    var tx = 0.0;
    for (final entry in current.entries) {
      // lo 是回环，算进总流量会误导，但单独报出来——用户可能想看。
      final before = previous?[entry.key];
      if (before == null || seconds <= 0) {
        // 首次没有基线：报 0，别把累计字节当成速率。
        sample['rx:${entry.key}'] = 0;
        sample['tx:${entry.key}'] = 0;
        continue;
      }
      final down = (entry.value.$1 - before.$1) / seconds;
      final up = (entry.value.$2 - before.$2) / seconds;

      // **按网卡分别报**（FinalShell 就是这样显示的：每块网卡一条线）。
      // 键名用 `rx:<网卡>` / `tx:<网卡>`，客户端按前缀分组建图。
      sample['rx:${entry.key}'] = down.round();
      sample['tx:${entry.key}'] = up.round();

      if (entry.key != 'lo') {
        rx += down;
        tx += up;
      }
    }
    sample['rxBytesPerSecond'] = rx.round();
    sample['txBytesPerSecond'] = tx.round();
    return sample;
  }

  /// 接口名 → (收到字节, 发出字节)。
  Map<String, (int, int)> _read() {
    final result = <String, (int, int)>{};
    for (final line in File('/proc/net/dev').readAsLinesSync().skip(2)) {
      final parts = line.split(':');
      if (parts.length != 2) continue;
      final name = parts[0].trim();
      final fields = parts[1].trim().split(RegExp(r'\s+'));
      if (fields.length < 9) continue;
      final rx = int.tryParse(fields[0]) ?? 0;
      final tx = int.tryParse(fields[8]) ?? 0;
      result[name] = (rx, tx);
    }
    return result;
  }
}

/// 运行时间。
class UptimeCollector implements Collector {
  @override
  String get name => 'uptime';

  @override
  Duration get interval => const Duration(seconds: 60);

  @override
  Privilege get needs => Privilege.user;

  @override
  Future<Availability> probe(HostProbe host) async {
    if (Platform.isWindows) {
      return const Availability.unavailable('Windows 上暂不支持');
    }
    return host.canRead('/proc/uptime')
        ? const Availability.available()
        : const Availability.unavailable('读不到 /proc/uptime');
  }

  @override
  Future<Sample> sample() async {
    final seconds = double.tryParse(
      File('/proc/uptime').readAsStringSync().split(' ').first,
    );
    return {'seconds': seconds ?? 0};
  }
}
