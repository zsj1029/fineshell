/// 文件管理：双栏（本地 ↔ 远端），拖拽/按钮传输。
///
/// 和 FinalShell 的用法一致：左边本机、右边远端，双击进目录，选中后
/// 按钮传输。有意不做成「代码项目的文件树」——那是 IDE 的形态，运维
/// 要的是看清两边、快速搬文件。
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:fs_client/fs_client.dart';
import 'package:path/path.dart' as p;

import '../session/host_session.dart';

/// 一侧的浏览状态。
class BrowsePane extends StatefulWidget {
  const BrowsePane({
    required this.title,
    required this.home,
    required this.list,
    required this.join,
    required this.dirname,
    required this.isRoot,
    required this.onActivate,
    this.onRefresh,
    this.trailing,
    super.key,
  });

  final String title;

  /// 起始目录。
  final String? home;

  /// 列目录；由调用方决定是本机还是远端。
  final Future<List<PaneEntry>> Function(String path) list;

  final String Function(String parent, String child) join;
  final String Function(String path) dirname;
  final bool Function(String path) isRoot;

  /// 双击文件 / 选中可用时回调。
  final void Function(PaneEntry? entry)? onActivate;

  final Future<void> Function()? onRefresh;

  /// 右侧的额外按钮（传输方向）。
  final Widget? trailing;

  @override
  State<BrowsePane> createState() => BrowsePaneState();
}

/// 一侧显示的一项：本机与远端统一成这个形状。
class PaneEntry {
  const PaneEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.size = 0,
    this.modified,
  });

  final String name;
  final String path;
  final bool isDirectory;
  final int size;
  final DateTime? modified;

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
}

class BrowsePaneState extends State<BrowsePane> {
  String? _path;
  List<PaneEntry> _entries = const [];
  PaneEntry? _selected;
  String? _error;
  bool _loading = false;

  /// 当前选中的项（外层用来决定传什么）。
  PaneEntry? get selection => _selected;

  /// 当前目录。
  String? get path => _path;

  @override
  void initState() {
    super.initState();
    _path = widget.home;
    if (_path != null) _load(_path!);
  }

  Future<void> _load(String path) async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final entries = await widget.list(path);
      if (!mounted) return;
      setState(() {
        _path = path;
        _entries = entries;
        _selected = null;
        _loading = false;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '$error';
        _loading = false;
      });
    }
  }

  /// 刷新当前目录（传输完用）。
  Future<void> refresh() async {
    final path = _path;
    if (path != null) await _load(path);
  }

  Future<void> _enter(PaneEntry entry) async {
    if (entry.isDirectory) {
      await _load(entry.path);
    } else {
      widget.onActivate?.call(entry);
    }
  }

  Future<void> _up() async {
    final path = _path;
    if (path == null || widget.isRoot(path)) return;
    await _load(widget.dirname(path));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 标题 + 路径
        Container(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
          color: scheme.surfaceContainer,
          child: Row(
            children: [
              Text(widget.title, style: const TextStyle(fontSize: 12)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _path ?? '(未连接)',
                  style: TextStyle(
                    fontSize: 11,
                    color: scheme.onSurfaceVariant,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                onPressed: _path == null ? null : _up,
                icon: const Icon(Icons.arrow_upward, size: 15),
                tooltip: '上一级',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
              ),
              IconButton(
                onPressed: _path == null ? null : refresh,
                icon: const Icon(Icons.refresh, size: 15),
                tooltip: '刷新',
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
              ),
              if (widget.trailing != null) ...[
                const SizedBox(width: 4),
                widget.trailing!,
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: _loading
              ? const Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : _error != null
              ? Padding(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(
                    _error!,
                    style: TextStyle(fontSize: 11, color: scheme.error),
                  ),
                )
              : _entries.isEmpty
              ? Center(
                  child: Text('空目录', style: TextStyle(color: scheme.outline)),
                )
              : ListView.builder(
                  itemCount: _entries.length,
                  itemBuilder: (context, index) {
                    final entry = _entries[index];
                    final selected = identical(entry, _selected);
                    return InkWell(
                      onTap: () => setState(() => _selected = entry),
                      onDoubleTap: () => _enter(entry),
                      onLongPress: () => _enter(entry),
                      child: Container(
                        color: selected
                            ? scheme.primary.withValues(alpha: 0.18)
                            : null,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 5,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              entry.isDirectory
                                  ? Icons.folder_outlined
                                  : Icons.insert_drive_file_outlined,
                              size: 14,
                              color: entry.isDirectory
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                entry.name,
                                style: const TextStyle(fontSize: 12),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Text(
                              entry.displaySize,
                              style: TextStyle(
                                fontSize: 10,
                                color: scheme.outline,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

/// 文件管理页：左右两栏 + 传输按钮。
class FileManagerPage extends StatefulWidget {
  const FileManagerPage({required this.session, super.key});

  final HostSession session;

  @override
  State<FileManagerPage> createState() => _FileManagerPageState();
}

class _FileManagerPageState extends State<FileManagerPage> {
  final _localKey = GlobalKey<BrowsePaneState>();
  final _remoteKey = GlobalKey<BrowsePaneState>();

  /// 传了多少 / 共多少（显示进度）。
  String? _progress;
  bool _transferring = false;

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final client = session.client;

    return Column(
      children: [
        Expanded(
          child: Row(
            children: [
              // ---- 本机 ----
              Expanded(
                child: BrowsePane(
                  key: _localKey,
                  title: '本机',
                  home: _localHome(),
                  list: _listLocal,
                  join: (parent, child) => p.join(parent, child),
                  dirname: (path) => p.dirname(path),
                  isRoot: (path) => p.dirname(path) == path,
                  onActivate: (entry) {},
                  trailing: IconButton(
                    onPressed: _transferring ? null : _uploadSelected,
                    icon: const Icon(Icons.arrow_forward, size: 16),
                    tooltip: '上传选中的到远端',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
              const VerticalDivider(width: 1),
              // ---- 远端 ----
              Expanded(
                child: BrowsePane(
                  key: _remoteKey,
                  title: '远端',
                  home: client.home,
                  list: (path) async {
                    final entries = await client.list(path);
                    return [
                      for (final entry in entries)
                        PaneEntry(
                          name: entry.name,
                          path: entry.path,
                          isDirectory: entry.isDirectory,
                          size: entry.size,
                          modified: entry.modified,
                        ),
                    ];
                  },
                  join: client.paths.join,
                  dirname: client.paths.dirname,
                  isRoot: client.paths.isRoot,
                  onActivate: (entry) {},
                  trailing: IconButton(
                    onPressed: _transferring ? null : _downloadSelected,
                    icon: const Icon(Icons.arrow_back, size: 16),
                    tooltip: '下载选中的到本机',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    padding: EdgeInsets.zero,
                  ),
                ),
              ),
            ],
          ),
        ),
        // ---- 底部状态 ----
        Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          child: Row(
            children: [
              if (_transferring)
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              if (_transferring) const SizedBox(width: 8),
              Text(
                _progress ?? '双击进入目录，选中后点箭头传输',
                style: const TextStyle(fontSize: 11),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---- 本机 ----

  static String _localHome() =>
      Platform.environment['USERPROFILE'] ??
      Platform.environment['HOME'] ??
      Directory.current.path;

  static Future<List<PaneEntry>> _listLocal(String path) async {
    final directory = Directory(path);
    if (!await directory.exists()) {
      throw FileSystemException('目录不存在', path);
    }
    final entries = <PaneEntry>[];
    await for (final entity in directory.list(followLinks: false)) {
      final stat = await entity.stat();
      final name = p.basename(entity.path);
      entries.add(
        PaneEntry(
          name: name,
          path: entity.path,
          isDirectory: stat.type == FileSystemEntityType.directory,
          size: stat.type == FileSystemEntityType.directory ? 0 : stat.size,
          modified: stat.modified,
        ),
      );
    }
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  // ---- 传输 ----

  Future<void> _uploadSelected() async {
    final source = _localKey.currentState?.selection;
    final remotePath = _remoteKey.currentState?.path;
    if (source == null || remotePath == null) {
      _say('先在本机一侧选中一个文件');
      return;
    }
    final client = widget.session.client;
    final target = client.paths.join(remotePath, source.name);

    if (source.isDirectory) {
      await _uploadDirectory(source, target);
    } else {
      await _run('上传 ${source.name}', () async {
        final file = File(source.path);
        final size = await file.length();
        await client.upload(
          target,
          file.openRead(),
          size: size,
          onProgress: (sent, total) {
            if (total != null && total > 0) {
              _say('上传 ${source.name} ${(sent / total * 100).floor()}%');
            }
          },
        );
      });
    }
    await _remoteKey.currentState?.refresh();
  }

  Future<void> _downloadSelected() async {
    final source = _remoteKey.currentState?.selection;
    final localPath = _localKey.currentState?.path;
    if (source == null || localPath == null) {
      _say('先在远端一侧选中一个文件');
      return;
    }
    final client = widget.session.client;
    final target = p.join(localPath, source.name);

    if (source.isDirectory) {
      await _downloadDirectory(source, target);
    } else {
      await _run('下载 ${source.name}', () async {
        final bytes = await client.readStream(
          source.path,
          onProgress: (received, total) {
            if (total > 0) {
              _say('下载 ${source.name} ${(received / total * 100).floor()}%');
            }
          },
        );
        await File(target).writeAsBytes(bytes, flush: true);
      });
    }
    await _localKey.currentState?.refresh();
  }

  /// 把本机的相对路径拼到远端根下。
  ///
  /// **不要用 `replaceAll(p.separator, '/')`**：那只是替换字符，遇到
  /// 混合分隔符或 `..` 之类的段就会错。这里用 `p.split` 按本机规则切开，
  /// 再用 remotes 的规则拼回去——两边的规则明确分开。
  static String _toRemote(AgentClient client, String root, String relative) =>
      client.paths.joinAll([root, ...p.split(relative)]);

  /// 递归上传目录。
  ///
  /// 先在本机列出全部文件（相对路径 + 大小），再逐个传。**先建远端目录**
  /// 再传文件，避免每个文件都触发一次 mkdir。
  Future<void> _uploadDirectory(PaneEntry source, String remoteRoot) async {
    final client = widget.session.client;
    final localRoot = source.path;

    // 先用本机遍历收集清单。
    final files = <({String relative, String absolute, int size})>[];
    final directories = <String>[];
    await for (final entity in Directory(
      localRoot,
    ).list(recursive: true, followLinks: false)) {
      final relative = p.relative(entity.path, from: localRoot);
      final stat = await entity.stat();
      if (stat.type == FileSystemEntityType.directory) {
        directories.add(relative);
      } else if (stat.type == FileSystemEntityType.file) {
        files.add((relative: relative, absolute: entity.path, size: stat.size));
      }
    }

    final total = files.fold<int>(0, (sum, file) => sum + file.size);
    var done = 0;

    await _run('${source.name}（${files.length} 个文件）', () async {
      await client.makeDirectory(remoteRoot);
      for (final relative in directories) {
        await client.makeDirectory(_toRemote(client, remoteRoot, relative));
      }
      for (final file in files) {
        final remotePath = _toRemote(client, remoteRoot, file.relative);
        await client.upload(
          remotePath,
          File(file.absolute).openRead(),
          size: file.size,
        );
        done += file.size;
        if (total > 0) {
          _say(
            '${source.name}：${files.length} 个文件，'
            '${(done / total * 100).floor()}%',
          );
        }
      }
    });
  }

  /// 递归下载目录。
  ///
  /// 用远端的 `fs.walk` 先拿到清单，再逐个下载——这样能显示总进度，也
  /// 能在中途出错时知道卡在哪。
  Future<void> _downloadDirectory(PaneEntry source, String localRoot) async {
    final client = widget.session.client;

    final entries = <({String path, bool isDirectory, int size})>[];
    await client.walk(source.path, (entry) {
      entries.add((
        path: entry.path,
        isDirectory: entry.isDirectory,
        size: entry.size,
      ));
    });

    final total = entries
        .where((entry) => !entry.isDirectory)
        .fold<int>(0, (sum, entry) => sum + entry.size);
    var done = 0;

    await _run('${source.name}（${entries.length} 项）', () async {
      for (final entry in entries) {
        // 用 p.relative 取相对路径：它会正确处理分隔符与尾随斜杠，
        // 不需要手工 substring + 正则剪前导分隔符。远端路径用 POSIX
        // 写法，所以 from 也要按 POSIX 规则解释——这里两条路径都来自
        // 远端，用同一个 context 即可。
        final relative = p.posix.relative(entry.path, from: source.path);
        final target = relative == '.'
            ? localRoot
            : p.join(localRoot, p.joinAll(relative.split('/')));

        if (entry.isDirectory) {
          await Directory(target).create(recursive: true);
          continue;
        }
        await Directory(p.dirname(target)).create(recursive: true);
        final bytes = await client.readStream(entry.path);
        await File(target).writeAsBytes(bytes, flush: true);
        done += entry.size;
        if (total > 0) {
          _say('${source.name}：${(done / total * 100).floor()}%');
        }
      }
    });
  }

  Future<void> _run(String label, Future<void> Function() work) async {
    setState(() {
      _transferring = true;
      _progress = label;
    });
    try {
      await work();
      _say('$label 完成');
    } on Object catch (error) {
      _say('$label 失败：$error');
    } finally {
      if (mounted) setState(() => _transferring = false);
    }
  }

  void _say(String message) {
    if (!mounted) return;
    setState(() => _progress = message);
  }
}
