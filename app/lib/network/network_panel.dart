/// 网络页：监听端口（上半）与所选端口的连接（下半）。还原 FinalShell 的「网络」页。
///
/// 数据每 3 秒从 agent 拉一次（`net.listen`）。没有上传/下载字节数与归属地，见
/// docs/baocode-comparison.md。
library;

import 'dart:async';

import 'package:fs_client/fs_client.dart';
import 'package:material_ui/material_ui.dart';

import '../geo/geo_locator.dart';
import '../session/host_session.dart';
import '../ui/codicons.dart';
import '../ui/ide_button.dart';
import '../ui/theme_colors.dart';

class NetworkPanel extends StatefulWidget {
  const NetworkPanel({required this.session, super.key});

  final HostSession session;

  @override
  State<NetworkPanel> createState() => _NetworkPanelState();
}

/// 监听端口表可以按哪一列排序。
enum NetListenerSort {
  name,
  pid,
  address,
  port,
  connections,
  remoteAddresses,
  upload,
  download,
}

/// 连接表可以按哪一列排序。
enum NetConnectionSort { local, remote, remotePort, location, upload, download }

/// 按某一列排序；方向由 [ascending] 决定。同值按端口（监听）/远端端口稳定排列。
List<NetListener> sortListeners(
  List<NetListener> items,
  NetListenerSort sort,
  bool ascending,
) {
  String lower(String? text) => (text ?? '').toLowerCase();
  int compare(NetListener a, NetListener b) => switch (sort) {
    NetListenerSort.name => lower(a.name).compareTo(lower(b.name)),
    NetListenerSort.pid => (a.pid ?? 0).compareTo(b.pid ?? 0),
    NetListenerSort.address => a.address.compareTo(b.address),
    NetListenerSort.port => a.port.compareTo(b.port),
    NetListenerSort.connections => a.connections.compareTo(b.connections),
    NetListenerSort.remoteAddresses => a.remoteAddresses.compareTo(
      b.remoteAddresses,
    ),
    NetListenerSort.upload => a.uploadBytes.compareTo(b.uploadBytes),
    NetListenerSort.download => a.downloadBytes.compareTo(b.downloadBytes),
  };
  final sorted = [...items]
    ..sort((a, b) {
      final result = compare(a, b);
      return result != 0 ? result : a.port.compareTo(b.port);
    });
  return ascending ? sorted : sorted.reversed.toList();
}

/// 按某一列排序连接。[locate] 用来得到「位置」列的排序键（IP 归属地）。
List<NetConnection> sortConnections(
  List<NetConnection> items,
  NetConnectionSort sort,
  bool ascending, {
  String Function(String ip)? locate,
}) {
  int compare(NetConnection a, NetConnection b) => switch (sort) {
    NetConnectionSort.local => a.localAddress.compareTo(b.localAddress),
    NetConnectionSort.remote => a.remoteAddress.compareTo(b.remoteAddress),
    NetConnectionSort.remotePort => a.remotePort.compareTo(b.remotePort),
    NetConnectionSort.location =>
      (locate?.call(a.remoteAddress) ?? '').compareTo(
        locate?.call(b.remoteAddress) ?? '',
      ),
    NetConnectionSort.upload => a.uploadBytes.compareTo(b.uploadBytes),
    NetConnectionSort.download => a.downloadBytes.compareTo(b.downloadBytes),
  };
  final sorted = [...items]
    ..sort((a, b) {
      final result = compare(a, b);
      return result != 0 ? result : a.remotePort.compareTo(b.remotePort);
    });
  return ascending ? sorted : sorted.reversed.toList();
}

class _NetworkPanelState extends State<NetworkPanel> {
  Timer? _timer;
  NetSnapshot? _snapshot;
  String? _error;
  bool _busy = false;

  /// 所选监听的 `地址:端口`；null 表示显示全部连接。
  String? _selected;

  /// 两张表各自的排序状态。
  NetListenerSort _listenerSort = NetListenerSort.port;
  bool _listenerAscending = true;
  NetConnectionSort _connSort = NetConnectionSort.upload;
  bool _connAscending = false;

  /// 点表头：同一列切换升降序，换列时从升序开始。
  void _toggleListenerSort(NetListenerSort sort) => setState(() {
    if (_listenerSort == sort) {
      _listenerAscending = !_listenerAscending;
    } else {
      _listenerSort = sort;
      _listenerAscending = true;
    }
  });

  void _toggleConnSort(NetConnectionSort sort) => setState(() {
    if (_connSort == sort) {
      _connAscending = !_connAscending;
    } else {
      _connSort = sort;
      _connAscending = true;
    }
  });

  /// 归属地库：载入前（或载入失败时）位置列显示 `—`。
  GeoLocator? _geo;

  @override
  void initState() {
    super.initState();
    unawaited(
      GeoLocator.load().then(
        (geo) {
          if (mounted) setState(() => _geo = geo);
        },
        onError: (Object _) {
          // 归属地库读不到就不显示位置，不影响网络页其余部分。
        },
      ),
    );
    // 先立刻拉一次，再按周期刷新（Timer.periodic 第一次要等满周期）。
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_busy) return;
    _busy = true;
    try {
      final snapshot = await widget.session.client.network();
      if (mounted) {
        setState(() {
          _snapshot = snapshot;
          _error = null;
        });
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _snapshot;
    return ColoredBox(
      color: themeColors['editor.background'],
      child: Column(
        children: [
          _Toolbar(
            summary: snapshot == null
                ? '读取中…'
                : '监听 ${snapshot.listeners.length} 个端口 · 连接 ${snapshot.connections.length} 个',
            onRefresh: _refresh,
          ),
          if (_error != null) _ErrorLine(_error!),
          Expanded(child: _body(snapshot)),
        ],
      ),
    );
  }

  Widget _body(NetSnapshot? snapshot) {
    if (snapshot == null) {
      return const SizedBox.shrink();
    }
    if (snapshot.unsupported != null) {
      return _Centered(snapshot.unsupported!);
    }
    final listeners = sortListeners(
      snapshot.listeners,
      _listenerSort,
      _listenerAscending,
    );
    NetListener? selected;
    for (final l in listeners) {
      if (_key(l) == _selected) selected = l;
    }
    final connections = sortConnections(
      selected == null
          ? snapshot.connections
          : [
              for (final c in snapshot.connections)
                if (_owns(selected, c)) c,
            ],
      _connSort,
      _connAscending,
      locate: (ip) => _geo?.describe(ip) ?? '',
    );
    return Column(
      children: [
        _Header([
          _Col(
            '进程',
            120,
            onTap: () => _toggleListenerSort(NetListenerSort.name),
            active: _listenerSort == NetListenerSort.name,
            ascending: _listenerAscending,
          ),
          _Col(
            'PID',
            70,
            onTap: () => _toggleListenerSort(NetListenerSort.pid),
            active: _listenerSort == NetListenerSort.pid,
            ascending: _listenerAscending,
          ),
          _Col(
            '监听 IP',
            160,
            onTap: () => _toggleListenerSort(NetListenerSort.address),
            active: _listenerSort == NetListenerSort.address,
            ascending: _listenerAscending,
          ),
          _Col(
            '端口',
            70,
            onTap: () => _toggleListenerSort(NetListenerSort.port),
            active: _listenerSort == NetListenerSort.port,
            ascending: _listenerAscending,
          ),
          _Col(
            '连接数',
            70,
            onTap: () => _toggleListenerSort(NetListenerSort.connections),
            active: _listenerSort == NetListenerSort.connections,
            ascending: _listenerAscending,
          ),
          _Col(
            'IP 数',
            70,
            onTap: () => _toggleListenerSort(NetListenerSort.remoteAddresses),
            active: _listenerSort == NetListenerSort.remoteAddresses,
            ascending: _listenerAscending,
          ),
          _Col(
            '上传',
            80,
            onTap: () => _toggleListenerSort(NetListenerSort.upload),
            active: _listenerSort == NetListenerSort.upload,
            ascending: _listenerAscending,
          ),
          _Col(
            '下载',
            80,
            onTap: () => _toggleListenerSort(NetListenerSort.download),
            active: _listenerSort == NetListenerSort.download,
            ascending: _listenerAscending,
          ),
        ]),
        Expanded(
          child: listeners.isEmpty
              ? const _Centered('没有监听端口（或本机看不到，需要 root）')
              : ListView(
                  children: [
                    for (final l in listeners)
                      _Row(
                        selected: _key(l) == _selected,
                        onTap: () => setState(() {
                          _selected = _key(l) == _selected ? null : _key(l);
                        }),
                        cells: [
                          _Cell(l.name ?? '—', 120),
                          _Cell(l.pid?.toString() ?? '—', 70),
                          _Cell(l.address, 160),
                          _Cell('${l.port}', 70),
                          _Cell('${l.connections}', 70),
                          _Cell('${l.remoteAddresses}', 70),
                          _Cell(formatBytes(l.uploadBytes), 80),
                          _Cell(formatBytes(l.downloadBytes), 80),
                        ],
                      ),
                  ],
                ),
        ),
        Container(height: 1, color: themeColors['panel.border']),
        _Header([
          _Col(
            '本地地址',
            180,
            onTap: () => _toggleConnSort(NetConnectionSort.local),
            active: _connSort == NetConnectionSort.local,
            ascending: _connAscending,
          ),
          _Col(
            '远端地址',
            180,
            onTap: () => _toggleConnSort(NetConnectionSort.remote),
            active: _connSort == NetConnectionSort.remote,
            ascending: _connAscending,
          ),
          _Col(
            '远端端口',
            90,
            onTap: () => _toggleConnSort(NetConnectionSort.remotePort),
            active: _connSort == NetConnectionSort.remotePort,
            ascending: _connAscending,
          ),
          _Col(
            '位置',
            110,
            onTap: () => _toggleConnSort(NetConnectionSort.location),
            active: _connSort == NetConnectionSort.location,
            ascending: _connAscending,
          ),
          _Col(
            '上传',
            80,
            onTap: () => _toggleConnSort(NetConnectionSort.upload),
            active: _connSort == NetConnectionSort.upload,
            ascending: _connAscending,
          ),
          _Col(
            '下载',
            80,
            onTap: () => _toggleConnSort(NetConnectionSort.download),
            active: _connSort == NetConnectionSort.download,
            ascending: _connAscending,
          ),
        ], trailing: selected == null ? '全部连接' : '所选端口的连接'),
        Expanded(
          child: connections.isEmpty
              ? const _Centered('没有已建立的连接')
              : ListView(
                  children: [
                    for (final c in connections)
                      _Row(
                        selected: false,
                        onTap: null,
                        cells: [
                          _Cell('${c.localAddress}:${c.localPort}', 180),
                          _Cell(c.remoteAddress, 180),
                          _Cell('${c.remotePort}', 90),
                          _Cell(_geo?.describe(c.remoteAddress) ?? '—', 110),
                          _Cell(formatBytes(c.uploadBytes), 80),
                          _Cell(formatBytes(c.downloadBytes), 80),
                        ],
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  static String _key(NetListener l) => '${l.address}:${l.port}';

  /// 与 agent 的 `listenerOwns` 同一规则：端口相同，且监听地址是通配或与本地地址相同。
  static bool _owns(NetListener l, NetConnection c) {
    if (c.localPort != l.port) return false;
    final wildcard =
        l.address == '0.0.0.0' || l.address == '::' || l.address == '*';
    return wildcard || c.localAddress == l.address;
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({required this.summary, required this.onRefresh});

  final String summary;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      color: themeColors['editorGroupHeader.tabsBackground'],
      child: Row(
        children: [
          Expanded(
            child: Text(
              summary,
              style: TextStyle(
                fontSize: 11,
                color: themeColors['descriptionForeground'],
              ),
            ),
          ),
          IdeButton(
            label: '刷新',
            icon: Codicons.sync,
            secondary: true,
            onPressed: () => unawaited(onRefresh()),
          ),
        ],
      ),
    );
  }
}

class _ErrorLine extends StatelessWidget {
  const _ErrorLine(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      color: themeColors['statusBar.background'],
      child: Text(
        text,
        style: TextStyle(fontSize: 11, color: themeColors['errorForeground']),
      ),
    );
  }
}

class _Centered extends StatelessWidget {
  const _Centered(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12,
          color: themeColors['descriptionForeground'],
        ),
      ),
    );
  }
}

class _Col {
  const _Col(
    this.title,
    this.width, {
    this.onTap,
    this.active = false,
    this.ascending = true,
  });

  final String title;
  final double width;

  /// 点表头排序；null 表示不可排序。
  final VoidCallback? onTap;

  /// 当前排序列，显示 ▲/▼ 并高亮。
  final bool active;
  final bool ascending;
}

class _Header extends StatelessWidget {
  const _Header(this.columns, {this.trailing});

  final List<_Col> columns;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 24,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      color: themeColors['sideBar.background'],
      child: Row(
        children: [
          for (final c in columns)
            SizedBox(
              width: c.width,
              child: InkWell(
                onTap: c.onTap,
                child: Text(
                  c.active ? '${c.title} ${c.ascending ? '▲' : '▼'}' : c.title,
                  style: TextStyle(
                    fontSize: 11,
                    color: c.active
                        ? themeColors['focusBorder']
                        : themeColors['descriptionForeground'],
                  ),
                ),
              ),
            ),
          if (trailing != null)
            Expanded(
              child: Text(
                trailing!,
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 10,
                  color: themeColors['descriptionForeground'],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 字节数 → 人读的单位（B / KB / MB / GB），一位小数。0 显示 `0`。
String formatBytes(int bytes) {
  if (bytes <= 0) return '0';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return unit == 0 ? '$bytes B' : '${value.toStringAsFixed(1)} ${units[unit]}';
}

class _Cell {
  const _Cell(this.text, this.width);
  final String text;
  final double width;
}

class _Row extends StatelessWidget {
  const _Row({
    required this.cells,
    required this.selected,
    required this.onTap,
  });

  final List<_Cell> cells;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        height: 22,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        color: selected ? themeColors['list.activeSelectionBackground'] : null,
        child: Row(
          children: [
            for (final c in cells)
              SizedBox(
                width: c.width,
                child: Text(
                  c.text,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'CascadiaMono',
                    color: selected
                        ? themeColors['list.activeSelectionForeground']
                        : themeColors['foreground'],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
