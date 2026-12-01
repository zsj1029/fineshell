/// 直接读内核的接口：`/proc` 文件与 `dart:ffi` 的系统调用，不调用外部命令。
///
/// 解析部分是纯函数（[parseStatLine] 等），可以拿样例文本测试；sysconf /
/// statvfs / kill / chmod 走 libc（Linux 与 macOS）。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// ---------------------------------------------------------------- /proc 解析

/// `/proc/<pid>/stat` 的要点。comm 可能含空格与括号，所以从**最后一个** `)` 之后
/// 开始切字段（字段 3 起）。
class ProcessStat {
  const ProcessStat({
    required this.pid,
    required this.comm,
    required this.state,
    required this.utime,
    required this.stime,
    required this.threads,
    required this.rssPages,
    required this.startTime,
  });

  final int pid;
  final String comm;
  final String state;

  /// 用户态与内核态 CPU 时间，单位是时钟滴答（CLK_TCK）。
  final int utime;
  final int stime;
  final int threads;

  /// 常驻内存，单位是页（乘页面大小得字节）。
  final int rssPages;

  /// 进程启动时刻（开机以来的时钟滴答数，field 22）。
  ///
  /// pid 会被内核复用，光按 pid 缓存进程信息会把新进程套上旧的命令行；
  /// `pid + startTime` 才能唯一确定一个进程。
  final int startTime;

  int get cpuTicks => utime + stime;
}

/// 解析一行 `/proc/<pid>/stat`。格式不对返回 null。
///
/// **只取需要的字段，不切整行**：`stat` 一行有 50 多个字段，早先用
/// `split(RegExp(r'\s+'))` 会为每个进程建一个 50 元素的字符串列表；四百
/// 多个进程、每 2 秒一轮，就是每秒上万个临时对象。这是监控时内存冲高
/// 的主要原因（实测峰值 44 MB，改完降到 23 MB）。
ProcessStat? parseStatLine(String line) {
  final open = line.indexOf('(');
  final close = line.lastIndexOf(')');
  if (open < 0 || close < open) return null;
  final pid = int.tryParse(line.substring(0, open).trim());
  if (pid == null) return null;
  final comm = line.substring(open + 1, close);

  // 字段 3 起依次是 state、…；utime=14、stime=15、threads=20、
  // starttime=22、rss=24，对应下表的下标 0/11/12/17/19/21。
  String? state;
  var utime = 0, stime = 0, threads = 0, startTime = 0, rss = 0;
  var field = 0;
  final length = line.length;
  var i = close + 1;
  while (i < length) {
    while (i < length && _isSpace(line.codeUnitAt(i))) {
      i++;
    }
    if (i >= length) break;
    final start = i;
    while (i < length && !_isSpace(line.codeUnitAt(i))) {
      i++;
    }
    switch (field) {
      case 0:
        state = line.substring(start, i);
      case 11:
        utime = int.tryParse(line.substring(start, i)) ?? 0;
      case 12:
        stime = int.tryParse(line.substring(start, i)) ?? 0;
      case 17:
        threads = int.tryParse(line.substring(start, i)) ?? 0;
      case 19:
        startTime = int.tryParse(line.substring(start, i)) ?? 0;
      case 21:
        rss = int.tryParse(line.substring(start, i)) ?? 0;
    }
    field++;
    // 字段 22（rss）是最后一个要的，后面的没必要再扫。
    if (field > 21) break;
  }
  if (state == null || field < 22) return null;
  return ProcessStat(
    pid: pid,
    comm: comm,
    state: state,
    utime: utime,
    stime: stime,
    threads: threads,
    rssPages: rss,
    startTime: startTime,
  );
}

/// `stat` 的字段分隔是空格或制表符；末尾的换行也算。
bool _isSpace(int code) => code == 0x20 || code == 0x09 || code == 0x0A;

/// `/proc/<pid>/status` 里的 `Uid:` 行（真实 uid 是第一个数）。
int? parseStatusUid(String text) {
  for (final line in text.split('\n')) {
    if (!line.startsWith('Uid:')) continue;
    final fields = line.substring(4).trim().split(RegExp(r'\s+'));
    if (fields.isEmpty) return null;
    return int.tryParse(fields.first);
  }
  return null;
}

/// `/etc/passwd`：uid → 用户名。
Map<int, String> parsePasswd(String text) {
  final names = <int, String>{};
  for (final line in text.split('\n')) {
    final parts = line.split(':');
    if (parts.length < 3) continue;
    final uid = int.tryParse(parts[2]);
    if (uid == null) continue;
    names[uid] = parts[0];
  }
  return names;
}

/// `/proc/self/mounts` 里的一行。
class MountEntry {
  const MountEntry({
    required this.device,
    required this.mountPoint,
    required this.fileSystem,
  });
  final String device;
  final String mountPoint;
  final String fileSystem;
}

/// 解析 `/proc/self/mounts`。字段以空格分开，路径里的空格等被转义成 `\040` 这类。
List<MountEntry> parseMounts(String text) {
  final result = <MountEntry>[];
  for (final line in text.split('\n')) {
    final parts = line.split(' ');
    if (parts.length < 3) continue;
    result.add(
      MountEntry(
        device: unescapeMountPath(parts[0]),
        mountPoint: unescapeMountPath(parts[1]),
        fileSystem: parts[2],
      ),
    );
  }
  return result;
}

/// 挂载表里的八进制转义（`\040` 空格、`\011` 制表、`\012` 换行、`\134` 反斜杠）。
String unescapeMountPath(String text) {
  final pattern = RegExp(r'\\([0-7]{3})');
  return text.replaceAllMapped(pattern, (match) {
    final code = int.parse(match.group(1)!, radix: 8);
    return String.fromCharCode(code);
  });
}

/// 磁盘使用率（百分比），与 `df` 的口径一致：`已用 / (已用 + 普通用户可用)`，
/// **向上取整**（`df` 用 ceiling：84.1% 显示 85%）。
///
/// 三个参数都是字节。总量为 0 或没有可写空间时返回 0。
int diskPercent({
  required int total,
  required int free,
  required int available,
}) {
  if (total <= 0) return 0;
  final used = total - free;
  if (used <= 0) return 0;
  final denominator = used + available;
  if (denominator <= 0) return 0;
  return (used * 100 + denominator - 1) ~/ denominator;
}

// ------------------------------------------------------------- 读 /proc（IO）

class ProcFs {
  ProcFs({this.root = '/proc'});

  /// `/proc` 所在的目录（测试时可以指到临时目录）。
  final String root;

  /// 所有数字命名的子目录（进程）。
  List<int> listPids() {
    final pids = <int>[];
    try {
      for (final entity in Directory(root).listSync(followLinks: false)) {
        final path = entity.path;
        // 不用 RegExp：四百多个条目，每轮建一次正则纯属浪费（它是常量，
        // 提到外面复用）。'/' 和 '\' 都是单字符，indexOf 从后往前找即可。
        final slash = path.lastIndexOf('/');
        final backslash = path.lastIndexOf(r'\');
        final at = slash > backslash ? slash : backslash;
        final pid = int.tryParse(path.substring(at + 1));
        if (pid != null) pids.add(pid);
      }
    } on Object {
      // /proc 读不到：当作没有进程。
    }
    return pids;
  }

  ProcessStat? stat(int pid) {
    try {
      return parseStatLine(File('$root/$pid/stat').readAsStringSync());
    } on Object {
      return null;
    }
  }

  int? uid(int pid) {
    try {
      return parseStatusUid(File('$root/$pid/status').readAsStringSync());
    } on Object {
      return null;
    }
  }

  /// 命令行参数（`/proc/<pid>/cmdline`，NUL 分隔）。
  List<String> cmdline(int pid) {
    try {
      final bytes = File('$root/$pid/cmdline').readAsBytesSync();
      return parseNulSeparated(bytes);
    } on Object {
      return const [];
    }
  }

  /// 可执行文件路径（`/proc/<pid>/exe` 链接目标）。
  String? exe(int pid) {
    try {
      return Link('$root/$pid/exe').targetSync();
    } on Object {
      return null;
    }
  }

  /// 当前进程的 uid（`/proc/self/status`）。
  int? selfUid() {
    try {
      return parseStatusUid(File('$root/self/status').readAsStringSync());
    } on Object {
      return null;
    }
  }
}

/// `/proc` 里的字段以 NUL 分隔，末尾也有一个 NUL；空段丢掉。
///
/// 命令行与环境变量都是这个格式：`cmdline` 的参数、`environ` 的 `KEY=VALUE`。
List<String> parseNulSeparated(List<int> bytes) {
  final text = utf8.decode(bytes, allowMalformed: true);
  return [
    for (final part in text.split('\u0000'))
      if (part.isNotEmpty) part,
  ];
}

// ---------------------------------------------------------------- libc（ffi）

DynamicLibrary? _libcCache;

DynamicLibrary _libc() {
  final cached = _libcCache;
  if (cached != null) return cached;
  final lib = Platform.isMacOS
      ? DynamicLibrary.open('libSystem.B.dylib')
      : DynamicLibrary.process();
  _libcCache = lib;
  return lib;
}

typedef _SysconfNative = Int64 Function(Int32);
typedef _SysconfDart = int Function(int);

// statvfs(const char *path, struct statvfs *buf)：路径在**前**，缓冲区在后。
typedef _StatvfsNative = Int32 Function(Pointer<Utf8>, Pointer<Uint8>);
typedef _StatvfsDart = int Function(Pointer<Utf8>, Pointer<Uint8>);

typedef _KillNative = Int32 Function(Int32, Int32);
typedef _KillDart = int Function(int, int);

typedef _ChmodNative = Int32 Function(Pointer<Utf8>, Int32);
typedef _ChmodDart = int Function(Pointer<Utf8>, int);

abstract final class Libc {
  static _SysconfDart? _sysconf;
  static _StatvfsDart? _statvfs;
  static _KillDart? _kill;
  static _ChmodDart? _chmod;

  static void _bind() {
    if (_sysconf != null) return;
    final lib = _libc();
    _sysconf = lib.lookupFunction<_SysconfNative, _SysconfDart>('sysconf');
    _statvfs = lib.lookupFunction<_StatvfsNative, _StatvfsDart>('statvfs');
    _kill = lib.lookupFunction<_KillNative, _KillDart>('kill');
    _chmod = lib.lookupFunction<_ChmodNative, _ChmodDart>('chmod');
  }

  /// `_SC_CLK_TCK`（Linux 上为 2）：每秒的时钟滴答数，通常 100。
  ///
  /// 非 Linux（没有 sysconf）或查不到时退回 100——Linux 各架构都是 100。
  static int clockTicks() {
    if (Platform.isWindows) return 100;
    try {
      _bind();
      final value = _sysconf!(2);
      return value > 0 ? value : 100;
    } on Object {
      return 100;
    }
  }

  /// `_SC_PAGESIZE`（Linux 上为 30）：一页的字节数，通常 4096。
  static int pageSize() {
    if (Platform.isWindows) return 4096;
    try {
      _bind();
      final value = _sysconf!(30);
      return value > 0 ? value : 4096;
    } on Object {
      return 4096;
    }
  }

  /// 一个文件系统的容量（字节）。
  static ({int total, int free, int available})? statvfs(String path) {
    if (Platform.isWindows) return null;
    _bind();
    final buffer = malloc<Uint8>(112);
    final utf8Path = path.toNativeUtf8();
    try {
      if (_statvfs!(utf8Path, buffer) != 0) return null;
      final data = ByteData.sublistView(buffer.asTypedList(112));
      final blockSize = data.getUint64(8, Endian.host); // f_frsize
      final blocks = data.getUint64(16, Endian.host);
      final free = data.getUint64(24, Endian.host);
      final available = data.getUint64(32, Endian.host);
      return (
        total: blocks * blockSize,
        free: free * blockSize,
        available: available * blockSize,
      );
    } finally {
      malloc.free(buffer);
      malloc.free(utf8Path);
    }
  }

  /// `kill(pid, 0)`：进程存在（且有权发信号）时返回 true。
  static bool exists(int pid) {
    _bind();
    return _kill!(pid, 0) == 0;
  }

  /// `chmod`。
  static bool chmod(String path, int mode) {
    _bind();
    final utf8Path = path.toNativeUtf8();
    try {
      return _chmod!(utf8Path, mode) == 0;
    } finally {
      malloc.free(utf8Path);
    }
  }
}
