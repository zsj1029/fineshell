/// 网络页：监听端口（上半）与所选端口的连接（下半）。还原 FinalShell 的「网络」页。
///
/// 数据每 3 秒从 agent 拉一次（`net.listen`）。上传/下载是**两次采样之间的
/// 速率**（字节/秒），不是累计总量——和 FinalShell 一致。第一次取表没有基线，
/// 速率显示 0，第二轮起才有值。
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
    NetListenerSort.upload => a.uploadRate.compareTo(b.uploadRate),
    NetListenerSort.download => a.downloadRate.compareTo(b.downloadRate),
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
    NetConnectionSort.upload => a.uploadRate.compareTo(b.uploadRate),
    NetConnectionSort.download => a.downloadRate.compareTo(b.downloadRate),
  };
  final sorted = [...items]
    ..sort((a, b) {
      final result = compare(a, b);
      return result != 0 ? result : a.remotePort.compareTo(b.remotePort);
    });
  return ascending ? sorted : sorted.reversed.toList();
}

/// 从全部连接里挑出属于 [listener] 的那些，并按方向分组。
///
/// - **入站**：别人连到这个监听端口的连接（端口相同，地址通配或一致）；
/// - **出站**：同一个进程主动连出去的连接。
///
/// 只看端口会把出站全漏掉：出站连接的本地端口是临时端口，跟监听端口无关，
/// 只能靠 pid 归到进程上。FinalShell 的网络页里两者是分开列的。
({List<NetConnection> inbound, List<NetConnection> outbound})
connectionsForListener(NetListener listener, List<NetConnection> all) {
  final wildcard =
      listener.address == '0.0.0.0' ||
      listener.address == '::' ||
      listener.address == '*';
  final inbound = <NetConnection>[];
  final outbound = <NetConnection>[];
  for (final c in all) {
    if (c.direction == NetDirection.outbound) {
      if (listener.pid != null && c.pid == listener.pid) outbound.add(c);
    } else if (c.localPort == listener.port &&
        (wildcard || c.localAddress == listener.address)) {
      inbound.add(c);
    }
  }
  return (inbound: inbound, outbound: outbound);
}

class _NetworkPanelState extends State<NetworkPanel> {
  Timer? _timer;
  NetSnapshot? _snapshot;
  String? _error;
  bool _busy = false;

  /// 所选监听的 `地址:端口`；null 表示显示全部连接。
  String? _selected;

  /// 连接区当前看的是入站还是出站。选中某个监听后，下方用页签区分。
  NetDirection _direction = NetDirection.inbound;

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

    // 选中某个监听时，下面分「入站 / 出站」两个页签。
    // 没选中时显示全部连接，不分页签。
    final grouped = selected == null
        ? (inbound: const <NetConnection>[], outbound: const <NetConnection>[])
        : connectionsForListener(selected, snapshot.connections);
    final inbound = grouped.inbound;
    final outbound = grouped.outbound;
    final shown = selected == null
        ? snapshot.connections
        : (_direction == NetDirection.inbound ? inbound : outbound);
    final connections = sortConnections(
      shown,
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
                          _Cell(formatRate(l.uploadRate), 80),
                          _Cell(formatRate(l.downloadRate), 80),
                        ],
                      ),
                  ],
                ),
        ),
        Container(height: 1, color: themeColors['panel.border']),
        if (selected != null)
          _DirectionTabs(
            selected: _direction,
            inbound: inbound.length,
            outbound: outbound.length,
            onSelect: (direction) => setState(() => _direction = direction),
          ),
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
        ], trailing: selected == null ? '全部连接' : '${selected.name ?? selected.address}:${selected.port}'),
        Expanded(
          child: connections.isEmpty
              ? _Centered(
                  selected == null
                      ? '没有已建立的连接'
                      : _direction == NetDirection.inbound
                      ? '这个端口没有入站连接'
                      : '这个进程没有出站连接',
                )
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
                          _Cell(formatRate(c.uploadRate), 80),
                          _Cell(formatRate(c.downloadRate), 80),
                        ],
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  static String _key(NetListener l) => '${l.address}:${l.port}';
}

/// 连接区的「入站 / 出站」页签。只在选中某个监听时出现。
class _DirectionTabs extends StatelessWidget {
  const _DirectionTabs({
    required this.selected,
    required this.inbound,
    required this.outbound,
    required this.onSelect,
  });

  final NetDirection selected;
  final int inbound;
  final int outbound;
  final ValueChanged<NetDirection> onSelect;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      color: themeColors['editorGroupHeader.tabsBackground'],
      child: Row(
        children: [
          _tab('入站', inbound, NetDirection.inbound),
          const SizedBox(width: 2),
          _tab('出站', outbound, NetDirection.outbound),
        ],
      ),
    );
  }

  Widget _tab(String label, int count, NetDirection direction) {
    final active = selected == direction;
    return InkWell(
      onTap: () => onSelect(direction),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        height: 26,
        decoration: BoxDecoration(
          color: active ? themeColors['editor.background'] : null,
          border: Border(
            bottom: BorderSide(
              color: active ? themeColors['focusBorder'] : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Center(
          widthFactor: 1,
          child: Text(
            '$label ($count)',
            style: TextStyle(
              fontSize: 11,
              color: active
                  ? themeColors['foreground']
                  : themeColors['descriptionForeground'],
            ),
          ),
        ),
      ),
    );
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

/// 每秒字节数 → 人读的速率（`1.2 MB/s`）。0 显示 `0`。
///
/// 和 [formatBytes] 分开：速率后面必须带 `/s`，否则用户会把它当成累计总量——
/// 这正是之前网络页的一个错误。
String formatRate(int bytesPerSecond) {
  if (bytesPerSecond <= 0) return '0';
  return '${formatBytes(bytesPerSecond)}/s';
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
