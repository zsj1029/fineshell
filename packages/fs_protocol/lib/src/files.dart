/// 文件系统的协议形状与路径工具。
///
/// 路径**一律用远端自己的写法**：agent 在握手时报告 `paths` 是 `posix`
/// 还是 `windows`，客户端按它拼路径。不要用本机的 `package:path` 顶层
/// 函数——Windows 客户端连 Linux 主机时会拼出反斜杠，文件树整个失效。
library;

/// 一个文件的元信息。
class FileEntry {
  const FileEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.isLink = false,
    this.size = 0,
    this.modified,
    this.mode,
  });

  /// 文件名（不含目录）。
  final String name;

  /// 完整路径（远端写法）。
  final String path;

  final bool isDirectory;
  final bool isLink;

  /// 字节数；目录为 0。
  final int size;

  /// 修改时间。
  final DateTime? modified;

  /// POSIX 权限位（如 0o755）；Windows 上为 null。
  final int? mode;

  /// 人类可读的大小。
  String get displaySize {
    if (isDirectory) return '';
    const units = ['B', 'K', 'M', 'G', 'T'];
    var value = size.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return unit == 0
        ? '${value.toInt()} B'
        : '${value.toStringAsFixed(value < 10 ? 1 : 0)} ${units[unit]}';
  }

  Map<String, Object?> toJson() => {
    'name': name,
    'path': path,
    'dir': isDirectory,
    if (isLink) 'link': true,
    'size': size,
    if (modified != null) 'mtime': modified!.millisecondsSinceEpoch ~/ 1000,
    if (mode != null) 'mode': mode,
  };

  factory FileEntry.fromJson(Map<String, Object?> json) => FileEntry(
    name: json['name'] as String? ?? '',
    path: json['path'] as String? ?? '',
    isDirectory: json['dir'] as bool? ?? false,
    isLink: json['link'] as bool? ?? false,
    size: (json['size'] as num?)?.toInt() ?? 0,
    modified: switch (json['mtime']) {
      final num seconds => DateTime.fromMillisecondsSinceEpoch(
        seconds.toInt() * 1000,
      ),
      _ => null,
    },
    mode: (json['mode'] as num?)?.toInt(),
  );
}

/// 按远端平台的写法拼路径。
///
/// 只做本包需要的那几件事：拼接、取父目录、取文件名、判断是否绝对路径。
/// 不做规范化（远端是什么样就是什么样），避免把 `..` 之类的语义改掉。
class RemotePath {
  const RemotePath(this.style);

  /// `posix` 或 `windows`（来自 [HostInfo.paths]）。
  final String style;

  bool get isWindows => style == 'windows';
  String get separator => isWindows ? r'\' : '/';

  /// 拼路径。已经绝对的不重复加分隔符。
  String join(String parent, String child) {
    if (parent.isEmpty) return child;
    if (child.startsWith('/') || child.startsWith(r'\')) {
      // 已经是绝对路径，忽略 parent。
      return child;
    }
    // Windows 盘符：C: 或 C:\
    if (isWindows && RegExp(r'^[A-Za-z]:$').hasMatch(parent)) {
      return '$parent$separator$child';
    }
    if (parent.endsWith('/') || parent.endsWith(r'\')) {
      return '$parent$child';
    }
    return '$parent$separator$child';
  }

  /// 依次拼接多段。
  ///
  /// 与逐次调 [join] 等价，但一次写清意图：`joinAll([root, ...p.split(rel)])`
  /// 比手工替换分隔符更不容易错（早先用正则剪前导分隔符，Windows 上
  /// 剪不掉 `\`，路径就拼歪了）。
  String joinAll(Iterable<String> parts) {
    var result = '';
    for (final part in parts) {
      if (part.isEmpty) continue;
      result = join(result, part);
    }
    return result;
  }

  /// 父目录；到根就返回根。
  String dirname(String path) {
    final trimmed = _trimTrailingSeparators(path);
    final index = isWindows
        ? _lastIndexOfAny(trimmed, [r'\', '/'])
        : trimmed.lastIndexOf('/');
    if (index < 0) return path;
    if (index == 0) return separator; // posix 的根
    // Windows 盘符根：C:\ → 保留盘符
    if (isWindows && index == 2 && trimmed[1] == ':') {
      return trimmed.substring(0, 3);
    }
    return trimmed.substring(0, index);
  }

  /// 文件名部分。
  String basename(String path) {
    final trimmed = _trimTrailingSeparators(path);
    final index = isWindows
        ? _lastIndexOfAny(trimmed, [r'\', '/'])
        : trimmed.lastIndexOf('/');
    if (index < 0) return trimmed;
    return trimmed.substring(index + 1);
  }

  bool isAbsolute(String path) {
    if (isWindows) {
      return RegExp(r'^([A-Za-z]:[\\/]|[\\/]{2})').hasMatch(path);
    }
    return path.startsWith('/');
  }

  /// 是否已经在根上（再往上没意义）。
  bool isRoot(String path) {
    final trimmed = _trimTrailingSeparators(path);
    if (trimmed.isEmpty) return true;
    if (isWindows) {
      return RegExp(r'^[A-Za-z]:[\\/]?$').hasMatch(trimmed) ||
          trimmed == r'\' ||
          RegExp(r'^[\\/]{2}[^\\/]+[\\/][^\\/]+[\\/]?$').hasMatch(trimmed);
    }
    return trimmed == '/';
  }

  /// 把用户输入里的 `~` 展开（远端家目录）。
  String expandHome(String path, String? home) {
    if (home == null || home.isEmpty) return path;
    if (path == '~') return home;
    if (path.startsWith('~/') || path.startsWith(r'~\')) {
      return join(home, path.substring(2));
    }
    return path;
  }

  static String _trimTrailingSeparators(String path) {
    var end = path.length;
    while (end > 1 && (path[end - 1] == '/' || path[end - 1] == r'\')) {
      end--;
    }
    return path.substring(0, end);
  }

  static int _lastIndexOfAny(String path, List<String> separators) {
    var best = -1;
    for (final separator in separators) {
      final index = path.lastIndexOf(separator);
      if (index > best) best = index;
    }
    return best;
  }
}
