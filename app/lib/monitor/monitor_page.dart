/// 监控：还原 FinalShell 的样子。
///
/// ## 它的实际布局（照截图量出来的）
///
/// ```text
/// ┌── 左栏（约 180px）──────────┬── 主区域 ────────────────────────┐
/// │ IP 192.168.17.59    [复制]  │ [1 台主机] [2 进程-192.168.17.59] │
/// │ ┌[系统信息]──────────────┐  │ PID    用户  内存   CPU  名称|命令 │
/// │ │ 运行 149 天            │  │ 2937702 root 9.2M  0.3  sshd|...  │
/// │ │ 负载 0.01,0.09,0.09    │  │ ...                              │
/// │ │ CPU   0%  [══]         │  │                                  │
/// │ │ 内存 4% 10.9G/251.5G[═]│  │                                  │
/// │ │ 交换 0% 0/2G    [══]   │  │                                  │
/// │ └────────────────────────┘  │                                  │
/// │ [CPU][内存][命令]           │                                  │
/// │ 6.2G   0.3  python3        │                                  │
/// │ 179.7M  0   gnome-shell    │                                  │
/// │ ...                        │                                  │
/// │ ↑65K ↓9K  enp1s0           │                                  │
/// │ ┌ 柱状图 + 时间轴 ───────┐ │                                  │
/// │ └────────────────────────┘ │                                  │
/// │ 路径        可用/大小       │                                  │
/// │ /dev       125.7G/125.7G   │                                  │
/// │ /run        25.1G/25.2G    │                                  │
/// │ /          141.2G/937.3G   │                                  │
/// │ [高级版]                   │                                  │
/// └────────────────────────────┴──────────────────────────────────┘
/// ```
///
/// 关键点（和上一版我做错的对比）：
///
/// 1. 左栏是**紧凑的数字 + 细进度条**，不是我之前那种大图表块；
/// 2. CPU/内存/交换是**一条细进度条 + 百分比**，不是折线图；
/// 3. 进程列表在左栏占一块，主区域还有完整的进程表；
/// 4. 网络是**柱状图**（每隔一段时间一根），不是连续折线；
/// 5. 磁盘是**表格**（路径 | 可用/大小），不是进度条。
///
/// BaoCode 没有监控模块，这一块完全自己设计。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:fs_client/fs_client.dart';
import 'package:material_ui/material_ui.dart';

import '../session/host_session.dart';
import 'process_detail_panel.dart';

/// 监控页：左栏概览 + 主区域进程表。
class MonitorPage extends StatefulWidget {
  const MonitorPage({required this.session, super.key});

  final HostSession session;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

class _MonitorPageState extends State<MonitorPage> {
  StreamSubscription<Map<String, Object?>>? _subscription;
  MetricSubscription? _metrics;
  Timer? _processTimer;

  List<CollectorInfo> _collectors = const [];
  String? _error;

  // ---- 概要数字 ----
  double? _cpuUsage;
  int? _cores;
  double? _memUsed;
  double? _memTotal;
  double? _swapUsed;
  double? _swapTotal;
  String _uptime = '';
  String _load = '';

  /// 网络：FinalShell 的柱状图，每根柱子是一秒的流量。
  final List<double> _netBars = [];
  String _netInterface = '';
  double _netDown = 0;
  double _netUp = 0;

  /// 磁盘表。
  List<(String mount, double usePercent, String detail)> _disks = const [];

  // ---- 进程表 ----
  List<ProcessInfo> _processes = const [];

  /// 选中的进程与它的详情（点进程表的一行打开）。
  int? _selectedPid;
  ProcessDetail? _detail;
  String? _detailError;
  bool _detailLoading = false;

  /// 选中一行：再点一次关掉。详情异步取，回来时若已换了选中项就丢弃。
  Future<void> _selectProcess(int pid) async {
    if (_selectedPid == pid) {
      setState(() => _selectedPid = null);
      return;
    }
    setState(() {
      _selectedPid = pid;
      _detail = null;
      _detailError = null;
      _detailLoading = true;
    });
    try {
      final detail = await widget.session.client.processDetail(pid);
      if (!mounted || _selectedPid != pid) return;
      setState(() {
        _detail = detail;
        _detailLoading = false;
      });
    } on Object catch (error) {
      if (!mounted || _selectedPid != pid) return;
      setState(() {
        _detailError = '$error';
        _detailLoading = false;
      });
    }
  }

  DiskSort _diskSort = DiskSort.usage;
  bool _diskAscending = false;

  /// 进程表各列宽度（表头可拖拽调整）。
  final Map<ProcessColumn, double> _columnWidths = {
    ProcessColumn.pid: 70,
    ProcessColumn.user: 80,
    ProcessColumn.memory: 76,
    ProcessColumn.cpu: 64,
    ProcessColumn.path: 180,
  };

  void _resizeColumn(ProcessColumn column, double delta) {
    final current = _columnWidths[column] ?? 70;
    setState(() {
      _columnWidths[column] = (current + delta).clamp(40.0, 400.0);
    });
  }

  void _setDiskSort(DiskSort sort) => setState(() {
    if (_diskSort == sort) {
      _diskAscending = !_diskAscending;
    } else {
      _diskSort = sort;
      _diskAscending = true;
    }
  });

  ProcessSort _processSort = ProcessSort.cpu;
  bool _processAscending = false;
  String _processFilter = '';

  /// 点表头：同一列切换升降序，换列时重新从升序开始。
  void _setProcessSort(ProcessSort sort) {
    setState(() {
      if (_processSort == sort) {
        _processAscending = !_processAscending;
      } else {
        _processSort = sort;
        _processAscending = true;
      }
    });
    _refreshProcesses();
  }

  @override
  void initState() {
    super.initState();
    _start();
    _pollProcesses();
  }

  Future<void> _start() async {
    final client = widget.session.client;
    try {
      // **两个请求并行**：查采集器列表要一次往返，订阅要另一次。串行时
      // 用户要先等列表回来才能订阅，多花一次往返（局域网几毫秒，但
      // 弱网下是几百毫秒）。订阅不传 names 就表示「全部可用的」，
      // 所以不需要等列表。
      final results = await Future.wait<Object>([
        client.collectors(),
        client.subscribeMetrics(intervalMs: 1000),
      ]);
      final collectors = results[0] as List<CollectorInfo>;
      if (!mounted) return;
      setState(() => _collectors = collectors);

      if (!collectors.any((collector) => collector.available)) {
        setState(() => _error = '这台机器上没有可用的采集器');
        return;
      }

      final metrics = results[1] as MetricSubscription;
      if (!mounted) {
        metrics.cancel();
        return;
      }
      _metrics = metrics;
      _subscription = metrics.rows.listen(
        _onRow,
        onError: (Object error) {
          if (mounted) setState(() => _error = '$error');
        },
        onDone: () {
          if (mounted) setState(() => _error = '指标流已断开');
        },
      );
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
  }

  /// 进程表每 2 秒刷一次。指标流是 1 秒，但进程表扫一次是 fork 一个
  /// `ps`，频率太高会浪费远端 CPU。
  void _pollProcesses() {
    // **先立刻拉一次**。`Timer.periodic` 第一次触发要等满一个周期，
    // 那 2 秒里进程表是空白的——用户看到的就是「进程列表要 2 秒才出来」。
    unawaited(_refreshProcesses());
    _processTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _refreshProcesses(),
    );
  }

  Future<void> _refreshProcesses() async {
    if (!mounted) return;
    // 断线期间不要发：请求会堆在可续传通道里，重连后一次性跑几千次 ps。
    if (!widget.session.connected) return;
    try {
      // 服务端只按内存或 CPU 排序；按别的列排时多取一些（默认 300 太少，
      // 排序后只看得到内存最大的那批），再在本地排。
      final byCpuOrMem =
          _processSort == ProcessSort.cpu || _processSort == ProcessSort.memory;
      final processes = await widget.session.client.processes(
        sort: _processSort == ProcessSort.cpu ? 'cpu' : 'mem',
        limit: byCpuOrMem ? 300 : 1000,
      );
      if (!mounted) return;
      setState(() => _processes = processes);
    } on Object {
      // 进程表刷新失败不该打断整个面板。
    }
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _metrics?.cancel();
    _processTimer?.cancel();
    super.dispose();
  }

  void _onRow(Map<String, Object?> row) {
    if (!mounted) return;

    if (row['cpu'] case final Map cpu) {
      final usage = (cpu['usage'] as num?)?.toDouble();
      if (usage != null) _cpuUsage = usage;
      final cores = (cpu['cores'] as num?)?.toInt();
      if (cores != null) _cores = cores;
    }

    if (row['memory'] case final Map memory) {
      _memTotal = (memory['total'] as num?)?.toDouble();
      _memUsed = (memory['used'] as num?)?.toDouble();
      if (memory['swapTotal'] case final num swapTotal) {
        final value = swapTotal.toDouble();
        _swapTotal = value;
        _swapUsed = value * ((memory['swapPercent'] as num?) ?? 0) / 100;
      }
    }

    if (row['load'] case final Map load) {
      String f(Object? value) => value is num ? value.toStringAsFixed(2) : '-';
      _load = '${f(load['load1'])}, ${f(load['load5'])}, ${f(load['load15'])}';
    }

    if (row['uptime'] case final Map uptime) {
      final seconds = (uptime['seconds'] as num?)?.toInt();
      if (seconds != null) _uptime = formatUptime(seconds);
    }

    // 网络：选主网卡，累积柱状图。
    if (row['network'] case final Map network) {
      double? best;
      String bestName = '';
      for (final entry in network.entries) {
        final key = entry.key as String;
        if (!key.startsWith('rx:')) continue;
        final name = key.substring(3);
        if (!isDisplayableInterface(name)) continue;
        final value = (entry.value as num?)?.toDouble() ?? 0;
        if (best == null || value > best) {
          best = value;
          bestName = name;
        }
      }
      if (bestName.isNotEmpty) {
        _netInterface = bestName;
        _netDown = (network['rx:$bestName'] as num?)?.toDouble() ?? 0;
        _netUp = (network['tx:$bestName'] as num?)?.toDouble() ?? 0;
        _netBars.add(_netDown);
        if (_netBars.length > 60) _netBars.removeAt(0);
      }
    }

    // 磁盘：采集器已过滤伪文件系统，并给出百分比 + 真实容量
    // （`used_` / `avail_` / `size_`，字节）。这里组合成「可用/大小」。
    if (row['disk.usage'] case final Map disk) {
      final entries = disk.map((k, v) => MapEntry(k.toString(), v));
      _disks = [
        for (final entry in entries.entries)
          if (entry.key.startsWith('used_'))
            (
              entry.key.substring('used_'.length),
              (entry.value as num).toDouble(),
              _diskDetail(
                entries['avail_${entry.key.substring('used_'.length)}'],
                entries['size_${entry.key.substring('used_'.length)}'],
              ),
            ),
      ];
    }

    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: SelectableText(
            _error!,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(context).colorScheme.error,
            ),
          ),
        ),
      );
    }

    // 监控页是普通 Text 组成的；包一层 SelectionArea 才能像网页一样
    // 拖选 + Ctrl+C 复制（终端是自绘的，用它自己的选区逻辑）。
    return SelectionArea(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ---- 左栏 ----
          SizedBox(
            width: 200,
            child: _SidePanel(
              host: widget.session.host,
              uptime: _uptime,
              load: _load,
              cpu: _cpuUsage,
              cores: _cores,
              memUsed: _memUsed,
              memTotal: _memTotal,
              swapUsed: _swapUsed,
              swapTotal: _swapTotal,
              processes: _processes,
              degraded: [
                for (final collector in _collectors)
                  if (!collector.available) collector,
              ],
              netBars: List.of(_netBars),
              netInterface: _netInterface,
              netDown: _netDown,
              netUp: _netUp,
              disks: sortDisks(_disks, _diskSort, _diskAscending),
              diskSort: _diskSort,
              diskAscending: _diskAscending,
              onDiskSort: _setDiskSort,
            ),
          ),
          const VerticalDivider(width: 1),
          // ---- 主区域：进程表（选中一行时，下方显示详情）----
          Expanded(
            child: Column(
              children: [
                Expanded(
                  child: _ProcessTable(
                    processes: _processes,
                    sort: _processSort,
                    ascending: _processAscending,
                    columnWidths: _columnWidths,
                    onColumnResized: _resizeColumn,
                    filter: _processFilter,
                    selectedPid: _selectedPid,
                    onSelect: _selectProcess,
                    onSortChanged: _setProcessSort,
                    onFilterChanged: (value) =>
                        setState(() => _processFilter = value),
                  ),
                ),
                if (_selectedPid != null) ...[
                  const Divider(height: 1),
                  SizedBox(
                    height: 240,
                    child: ProcessDetailPanel(
                      pid: _selectedPid!,
                      detail: _detail,
                      error: _detailError,
                      loading: _detailLoading,
                      onClose: () => setState(() => _selectedPid = null),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 「可用/大小」的文字；拿不到容量时退回空（界面显示百分比）。
  static String _diskDetail(Object? avail, Object? size) {
    if (avail is! num || size is! num) return '';
    return '${_bytes(avail.toInt())}/${_bytes(size.toInt())}';
  }

  /// 字节 → `460M` / `17.3G` 这样的短写法（和 `df -h` 的观感一致）。
  static String _bytes(int bytes) {
    if (bytes <= 0) return '0';
    const units = ['B', 'K', 'M', 'G', 'T'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    final text = value >= 10 || value == value.roundToDouble()
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
    return '$text${units[unit]}';
  }
}

/// 左栏：IP、系统信息、进程摘要、网络柱状图、磁盘表。
class _SidePanel extends StatelessWidget {
  const _SidePanel({
    required this.host,
    required this.uptime,
    required this.load,
    required this.cpu,
    required this.cores,
    required this.memUsed,
    required this.memTotal,
    required this.swapUsed,
    required this.swapTotal,
    required this.processes,
    required this.degraded,
    required this.netBars,
    required this.netInterface,
    required this.netDown,
    required this.netUp,
    required this.disks,
    required this.diskSort,
    required this.diskAscending,
    required this.onDiskSort,
  });

  final String host;
  final String uptime;
  final String load;
  final double? cpu;
  final int? cores;
  final double? memUsed;
  final double? memTotal;
  final double? swapUsed;
  final double? swapTotal;
  final List<ProcessInfo> processes;

  /// 不可用的采集器（左栏底部说明原因）。
  final List<CollectorInfo> degraded;

  final List<double> netBars;
  final String netInterface;
  final double netDown;
  final double netUp;
  final List<(String, double, String)> disks;
  final DiskSort diskSort;
  final bool diskAscending;
  final void Function(DiskSort sort) onDiskSort;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      color: scheme.surfaceContainerLow,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
        children: [
          // IP 行
          Row(
            children: [
              Text('IP', style: TextStyle(fontSize: 10, color: scheme.outline)),
              const SizedBox(width: 4),
              Expanded(child: Text(host, style: const TextStyle(fontSize: 11))),
            ],
          ),
          const SizedBox(height: 8),

          // 系统信息块
          _Panel(
            title: '系统信息',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      '运行',
                      style: TextStyle(fontSize: 10, color: scheme.outline),
                    ),
                    const Spacer(),
                    Text(uptime, style: const TextStyle(fontSize: 10)),
                  ],
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Text(
                      '负载',
                      style: TextStyle(fontSize: 10, color: scheme.outline),
                    ),
                    const Spacer(),
                    Text(load, style: const TextStyle(fontSize: 10)),
                  ],
                ),
                const SizedBox(height: 6),
                _MeterRow(
                  label: 'CPU',
                  percent: cpu,
                  detail: cores == null ? '' : '$cores 核',
                ),
                const SizedBox(height: 4),
                _MeterRow(
                  label: '内存',
                  percent: _percent(memUsed, memTotal),
                  detail: memTotal == null
                      ? ''
                      : '${formatBytes(memUsed ?? 0)}/'
                            '${formatBytes(memTotal!)}',
                ),
                const SizedBox(height: 4),
                if (swapTotal != null && swapTotal! > 0)
                  _MeterRow(
                    label: '交换',
                    percent: _percent(swapUsed, swapTotal),
                    detail:
                        '${formatBytes(swapUsed ?? 0)}/'
                        '${formatBytes(swapTotal!)}',
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),

          // 进程摘要（取占用最高的几行；不在这里排序，排序在主区域的进程表）
          _Panel(
            title: null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 列表头：和下面每行的列宽一致，数字列右对齐。
                Row(
                  children: [
                    SizedBox(
                      width: 44,
                      child: Text(
                        '内存',
                        textAlign: TextAlign.right,
                        style: TextStyle(fontSize: 10, color: scheme.outline),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 28,
                      child: Text(
                        'CPU',
                        textAlign: TextAlign.right,
                        style: TextStyle(fontSize: 10, color: scheme.outline),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '名称',
                      style: TextStyle(fontSize: 10, color: scheme.outline),
                    ),
                  ],
                ),
                for (final process in processes.take(6))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 1),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 44,
                          child: Text(
                            formatBytes(process.memory.toDouble()),
                            style: const TextStyle(fontSize: 9),
                            textAlign: TextAlign.right,
                          ),
                        ),
                        const SizedBox(width: 6),
                        SizedBox(
                          width: 28,
                          child: Text(
                            process.cpu.toStringAsFixed(1),
                            style: const TextStyle(fontSize: 9),
                            textAlign: TextAlign.right,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _processName(process.command),
                            style: const TextStyle(fontSize: 9),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 8),

          // 网络：柱状图
          if (netBars.isNotEmpty) ...[
            Row(
              children: [
                Icon(Icons.arrow_upward, size: 9, color: scheme.tertiary),
                Text(
                  formatRate(netUp),
                  style: TextStyle(fontSize: 9, color: scheme.tertiary),
                ),
                const SizedBox(width: 6),
                Icon(Icons.arrow_downward, size: 9, color: scheme.secondary),
                Text(
                  formatRate(netDown),
                  style: TextStyle(fontSize: 9, color: scheme.secondary),
                ),
                const Spacer(),
                Text(
                  netInterface,
                  style: TextStyle(fontSize: 9, color: scheme.outline),
                ),
              ],
            ),
            const SizedBox(height: 2),
            SizedBox(
              height: 48,
              child: CustomPaint(
                painter: _BarChartPainter(
                  values: netBars,
                  color: scheme.secondary,
                  gridColor: scheme.outlineVariant.withValues(alpha: 0.3),
                ),
                size: const Size(double.infinity, 48),
              ),
            ),
            const SizedBox(height: 8),
          ],

          // 不可用的采集器：说明原因，不静默少数据
          if (degraded.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                [
                  for (final collector in degraded)
                    '${collector.name}：${collector.reason ?? "未知原因"}',
                ].join('\n'),
                style: TextStyle(fontSize: 9, color: scheme.outline),
              ),
            ),

          // 磁盘表
          if (disks.isNotEmpty)
            _Panel(
              title: null,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => onDiskSort(DiskSort.path),
                          child: Text(
                            diskSort == DiskSort.path
                                ? '路径 ${diskAscending ? '▲' : '▼'}'
                                : '路径',
                            style: TextStyle(
                              fontSize: 9,
                              color: diskSort == DiskSort.path
                                  ? scheme.primary
                                  : scheme.outline,
                            ),
                          ),
                        ),
                      ),
                      InkWell(
                        onTap: () => onDiskSort(DiskSort.usage),
                        child: Text(
                          diskSort == DiskSort.usage
                              ? '可用/大小 ${diskAscending ? '▲' : '▼'}'
                              : '可用/大小',
                          style: TextStyle(
                            fontSize: 9,
                            color: diskSort == DiskSort.usage
                                ? scheme.primary
                                : scheme.outline,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const Divider(height: 5),
                  for (final (mount, percent, detail) in disks)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 1),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              mount,
                              style: const TextStyle(fontSize: 9),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Text(
                            detail.isEmpty
                                ? '${percent.toStringAsFixed(0)}%'
                                : detail,
                            style: TextStyle(
                              fontSize: 9,
                              color: _diskColor(percent, scheme),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  static Color _diskColor(double percent, ColorScheme scheme) => percent >= 85
      ? scheme.error
      : percent >= 70
      ? const Color(0xFFE5C07B)
      : scheme.onSurface;

  static double? _percent(double? used, double? total) =>
      (used == null || total == null || total <= 0) ? null : used / total * 100;

  /// `sshd|sshd: root@pts/0` → `sshd`。
  static String _processName(String command) {
    final bar = command.indexOf('|');
    return bar > 0 ? command.substring(0, bar) : command;
  }
}

/// 一行：名称 + 百分比 + 细进度条 + 详情。
///
/// 这是 FinalShell 左栏 CPU/内存/交换的样式——不是折线图，是**细条**。
class _MeterRow extends StatelessWidget {
  const _MeterRow({
    required this.label,
    required this.percent,
    required this.detail,
  });

  final String label;
  final double? percent;
  final String detail;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final value = percent;
    final color = value == null
        ? scheme.outline
        : value >= 85
        ? scheme.error
        : value >= 70
        ? const Color(0xFFE5C07B)
        : scheme.primary;
    return Row(
      children: [
        SizedBox(
          width: 28,
          child: Text(
            label,
            style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
          ),
        ),
        SizedBox(
          width: 30,
          child: Text(
            value == null ? '—' : '${value.toStringAsFixed(0)}%',
            style: TextStyle(fontSize: 10, color: color),
            textAlign: TextAlign.right,
          ),
        ),
        const SizedBox(width: 5),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                detail,
                style: TextStyle(fontSize: 9, color: scheme.outline),
                textAlign: TextAlign.right,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 1),
              ClipRRect(
                borderRadius: BorderRadius.circular(1),
                child: LinearProgressIndicator(
                  value: ((value ?? 0) / 100).clamp(0, 1),
                  minHeight: 3,
                  backgroundColor: scheme.surfaceContainerHighest,
                  valueColor: AlwaysStoppedAnimation(color),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 进程表里可以拖拽调整宽度的列（「名称|命令行」自适应剩余宽度）。
enum ProcessColumn { pid, user, memory, cpu, path }

/// 进程表可以按哪一列排序。
enum ProcessSort { pid, user, memory, cpu, command, path }

/// 按某一列排序；方向由 [ascending] 决定。同值时按 PID 排，顺序稳定。
List<ProcessInfo> sortProcesses(
  List<ProcessInfo> items,
  ProcessSort sort,
  bool ascending,
) {
  int compare(ProcessInfo a, ProcessInfo b) => switch (sort) {
    ProcessSort.pid => a.pid.compareTo(b.pid),
    ProcessSort.user => a.user.toLowerCase().compareTo(b.user.toLowerCase()),
    ProcessSort.memory => a.memory.compareTo(b.memory),
    ProcessSort.cpu => a.cpu.compareTo(b.cpu),
    ProcessSort.command => a.command.toLowerCase().compareTo(
      b.command.toLowerCase(),
    ),
    ProcessSort.path => a.executable.toLowerCase().compareTo(
      b.executable.toLowerCase(),
    ),
  };
  final sorted = [...items]
    ..sort((a, b) {
      final result = compare(a, b);
      if (result != 0) return result;
      return a.pid.compareTo(b.pid);
    });
  return ascending ? sorted : sorted.reversed.toList();
}

/// 磁盘表可以按哪一列排序。
enum DiskSort { path, usage }

/// 磁盘表排序；方向由 [ascending] 决定。同值时按路径。
List<(String, double, String)> sortDisks(
  List<(String, double, String)> disks,
  DiskSort sort,
  bool ascending,
) {
  final sorted = [...disks]
    ..sort((a, b) {
      final result = switch (sort) {
        DiskSort.path => a.$1.compareTo(b.$1),
        DiskSort.usage => a.$2.compareTo(b.$2),
      };
      return result != 0 ? result : a.$1.compareTo(b.$1);
    });
  return ascending ? sorted : sorted.reversed.toList();
}

/// 主区域的进程表。
class _ProcessTable extends StatelessWidget {
  const _ProcessTable({
    required this.processes,
    required this.sort,
    required this.ascending,
    required this.columnWidths,
    required this.onColumnResized,
    required this.filter,
    required this.onSortChanged,
    required this.onFilterChanged,
    this.selectedPid,
    this.onSelect,
  });

  final List<ProcessInfo> processes;
  final ProcessSort sort;
  final bool ascending;

  /// 各列宽度；「名称|命令行」占剩余宽度，不在这里。
  final Map<ProcessColumn, double> columnWidths;
  final void Function(ProcessColumn column, double delta) onColumnResized;
  final String filter;
  final void Function(ProcessSort sort) onSortChanged;
  final void Function(String filter) onFilterChanged;

  /// 当前选中的进程；高亮它的行。
  final int? selectedPid;

  /// 点一行：选中（或取消选中）这个进程。
  final void Function(int pid)? onSelect;

  double _widthOf(ProcessColumn column) => columnWidths[column] ?? 70;

  /// 一行里的一格：固定宽度，右侧留 8px 间距（否则 CPU 会贴着命令行）。
  Widget _rowCell(ProcessColumn column, Widget child) => SizedBox(
    width: _widthOf(column),
    child: Padding(padding: const EdgeInsets.only(right: 8), child: child),
  );

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final visible = sortProcesses(
      filter.isEmpty
          ? processes
          : [
              for (final process in processes)
                if (process.command.toLowerCase().contains(
                      filter.toLowerCase(),
                    ) ||
                    process.user.toLowerCase().contains(filter.toLowerCase()))
                  process,
            ],
      sort,
      ascending,
    );

    return Column(
      children: [
        // 过滤框
        Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          color: scheme.surfaceContainer,
          child: Row(
            children: [
              Icon(Icons.search, size: 13, color: scheme.outline),
              const SizedBox(width: 6),
              Expanded(
                child: TextField(
                  onChanged: onFilterChanged,
                  style: const TextStyle(fontSize: 11),
                  decoration: const InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: '按名称或用户过滤',
                    hintStyle: TextStyle(fontSize: 11),
                  ),
                ),
              ),
              Text(
                '${visible.length} 个进程',
                style: TextStyle(fontSize: 10, color: scheme.outline),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        // 表头
        Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          color: scheme.surfaceContainerHigh,
          child: Row(
            children: [
              _ResizableHeaderCell(
                width: _widthOf(ProcessColumn.pid),
                onResize: (delta) => onColumnResized(ProcessColumn.pid, delta),
                child: _HeaderCell(
                  'PID',
                  onTap: () => onSortChanged(ProcessSort.pid),
                  active: sort == ProcessSort.pid,
                  ascending: ascending,
                ),
              ),
              _ResizableHeaderCell(
                width: _widthOf(ProcessColumn.user),
                onResize: (delta) => onColumnResized(ProcessColumn.user, delta),
                child: _HeaderCell(
                  '用户',
                  onTap: () => onSortChanged(ProcessSort.user),
                  active: sort == ProcessSort.user,
                  ascending: ascending,
                ),
              ),
              _ResizableHeaderCell(
                width: _widthOf(ProcessColumn.memory),
                onResize: (delta) =>
                    onColumnResized(ProcessColumn.memory, delta),
                child: _HeaderCell(
                  '内存',
                  align: TextAlign.right,
                  onTap: () => onSortChanged(ProcessSort.memory),
                  active: sort == ProcessSort.memory,
                  ascending: ascending,
                ),
              ),
              _ResizableHeaderCell(
                width: _widthOf(ProcessColumn.cpu),
                onResize: (delta) => onColumnResized(ProcessColumn.cpu, delta),
                child: _HeaderCell(
                  'CPU',
                  align: TextAlign.right,
                  onTap: () => onSortChanged(ProcessSort.cpu),
                  active: sort == ProcessSort.cpu,
                  ascending: ascending,
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 6),
                  child: _HeaderCell(
                    '名称|命令行',
                    onTap: () => onSortChanged(ProcessSort.command),
                    active: sort == ProcessSort.command,
                    ascending: ascending,
                  ),
                ),
              ),
              _ResizableHeaderCell(
                width: _widthOf(ProcessColumn.path),
                // 最后一列：只有左边那条拖拽条（与「名称|命令行」之间的缝）。
                // 右边是窗口边缘，没有下一列，不该再画一条。
                resizeOnLeft: true,
                resizeOnRight: false,
                onResize: (delta) => onColumnResized(ProcessColumn.path, delta),
                child: _HeaderCell(
                  '位置',
                  onTap: () => onSortChanged(ProcessSort.path),
                  active: sort == ProcessSort.path,
                  ascending: ascending,
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        // 行
        Expanded(
          child: ListView.builder(
            itemCount: visible.length,
            itemBuilder: (context, index) {
              final process = visible[index];
              final selected = process.pid == selectedPid;
              return InkWell(
                onTap: onSelect == null ? null : () => onSelect!(process.pid),
                child: Container(
                  height: 20,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  color: selected
                      ? scheme.primaryContainer
                      : index.isEven
                      ? null
                      : scheme.surfaceContainerLowest.withValues(alpha: 0.3),
                  child: Row(
                    children: [
                      _rowCell(
                        ProcessColumn.pid,
                        Text(
                          '${process.pid}',
                          style: const TextStyle(fontSize: 10),
                        ),
                      ),
                      _rowCell(
                        ProcessColumn.user,
                        Text(
                          process.user,
                          style: const TextStyle(fontSize: 10),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      _rowCell(
                        ProcessColumn.memory,
                        Text(
                          formatBytes(process.memory.toDouble()),
                          style: const TextStyle(fontSize: 10),
                          textAlign: TextAlign.right,
                        ),
                      ),
                      _rowCell(
                        ProcessColumn.cpu,
                        Text(
                          process.cpu.toStringAsFixed(1),
                          style: TextStyle(
                            fontSize: 10,
                            color: process.cpu >= 50
                                ? scheme.error
                                : scheme.onSurface,
                          ),
                          textAlign: TextAlign.right,
                        ),
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: _CommandCell(process.command),
                        ),
                      ),
                      SizedBox(
                        width: _widthOf(ProcessColumn.path),
                        // 只留左 8：表头这一格左边是拖拽条（8px），右边
                        // 直接贴窗口边（最后一列），没有右下留白。
                        child: Padding(
                          padding: const EdgeInsets.only(left: 8, right: 4),
                          child: Text(
                            process.executable,
                            style: TextStyle(
                              fontSize: 10,
                              color: scheme.outline,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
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

/// `名称|命令行`：名称正常色，命令行淡色（FinalShell 的写法）。
class _CommandCell extends StatelessWidget {
  const _CommandCell(this.command);

  final String command;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bar = command.indexOf('|');
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: bar > 0 ? command.substring(0, bar) : command,
            style: TextStyle(fontSize: 10, color: scheme.onSurface),
          ),
          if (bar > 0)
            TextSpan(
              text: command.substring(bar),
              style: TextStyle(fontSize: 10, color: scheme.outline),
            ),
        ],
      ),
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _HeaderCell extends StatelessWidget {
  const _HeaderCell(
    this.label, {
    this.align = TextAlign.left,
    this.onTap,
    this.active = false,
    this.ascending = true,
  });

  final String label;
  final TextAlign align;
  final VoidCallback? onTap;
  final bool active;

  /// 当前列的排序方向，显示成 ▲/▼。
  final bool ascending;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final content = Text(
      active ? '$label ${ascending ? '▲' : '▼'}' : label,
      style: TextStyle(
        fontSize: 10,
        color: active ? scheme.primary : scheme.onSurfaceVariant,
      ),
      textAlign: align,
    );
    if (onTap == null) return content;
    return InkWell(onTap: onTap, child: content);
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.title, required this.child});

  final String? title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.5)),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null) ...[
            Text(
              title!,
              style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 4),
          ],
          child,
        ],
      ),
    );
  }
}

/// 网络柱状图（FinalShell 用的是柱不是线）。
class _BarChartPainter extends CustomPainter {
  _BarChartPainter({
    required this.values,
    required this.color,
    required this.gridColor,
  });

  final List<double> values;
  final Color color;
  final Color gridColor;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = gridColor
      ..strokeWidth = 0.5;
    for (var i = 1; i <= 3; i++) {
      final y = size.height * i / 4;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    if (values.isEmpty) return;

    final top = math.max(values.reduce(math.max), 1024);
    final barWidth = size.width / 60;
    final paint = Paint()..color = color.withValues(alpha: 0.8);
    for (var i = 0; i < values.length; i++) {
      final ratio = (values[i] / top).clamp(0.0, 1.0);
      final height = size.height * ratio;
      final x = size.width - (values.length - i) * barWidth;
      canvas.drawRect(
        Rect.fromLTWH(x, size.height - height, barWidth * 0.7, height),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_BarChartPainter oldDelegate) =>
      oldDelegate.values.length != values.length;
}

// ---- 纯逻辑：为可测而公开 ----

/// 是不是值得显示的网卡。
///
/// FinalShell 会让你选网卡；这里自动过滤掉虚拟设备，避免一屏几十条
/// （实测一台跑 Docker 的机器有十几个 `br-xxx`，会把真实网卡淹没）。
bool isDisplayableInterface(String name) {
  if (name.isEmpty || name == 'lo') return false;
  const virtualPrefixes = [
    'veth',
    'docker',
    'br-',
    'virbr',
    'vnet',
    'tun',
    'tap',
    'wg',
    'cni',
    'flannel',
    'cali',
    'kube',
  ];
  for (final prefix in virtualPrefixes) {
    if (name.startsWith(prefix)) return false;
  }
  return true;
}

/// 速率（字节每秒）转成人读的字符串。
String formatRate(double? bytesPerSecond) {
  if (bytesPerSecond == null) return '—';
  if (bytesPerSecond < 1) return '0B/s';
  const units = ['B', 'K', 'M', 'G'];
  var value = bytesPerSecond;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) return '${value.round()}B/s';
  return '${value.toStringAsFixed(1)}${units[unit]}/s';
}

/// 字节数转成人读的字符串。
///
/// 小数位的规则：**换到更大的单位之后**再看数值。`251.5G` 要保留一位
/// 小数，`1023B` 不该有小数——按「当前单位下的值 < 10 才保留一位」
/// 判断，而不是按原始字节数。
String formatBytes(double bytes) {
  if (bytes <= 0) return '0B';
  const units = ['B', 'K', 'M', 'G', 'T'];
  var value = bytes;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  // 字节不给小数（`1023B` 比 `1023.0B` 清楚）；更大的单位**始终**一位
  // 小数——FinalShell 的截图里是 `251.5G`、`937.3G`、`125.7G`。
  if (unit == 0) return '${value.round()}B';
  return '${value.toStringAsFixed(1)}${units[unit]}';
}

/// 运行秒数转成「N 天 N 小时」这类。
String formatUptime(int seconds) {
  final days = seconds ~/ 86400;
  final hours = (seconds % 86400) ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  if (days > 0) return '$days 天 $hours 小时';
  if (hours > 0) return '$hours 小时 $minutes 分';
  return '$minutes 分';
}

/// 表头里的一格：边缘可以拖拽调整列宽。
///
/// 每列画**右边**那条拖拽条（它调整的是自己的宽度）；最后一列的右边
/// 没有下一列，传 `resizeOnRight: false` 去掉。「位置」列左边还要有一条
/// （「名称|命令行」与它之间的缝），那是 `resizeOnLeft`。
class _ResizableHeaderCell extends StatelessWidget {
  const _ResizableHeaderCell({
    required this.width,
    required this.onResize,
    required this.child,
    this.resizeOnLeft = false,
    this.resizeOnRight = true,
  });

  final double width;

  /// 拖动时的水平位移（像素）。
  final ValueChanged<double> onResize;
  final Widget child;

  /// 左侧有拖拽条（向左拖是加宽这一列）。
  final bool resizeOnLeft;

  /// 右侧有拖拽条（向右拖是加宽这一列）。最后一列设为 false。
  final bool resizeOnRight;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    Widget handle({required bool left}) => MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (details) => onResize(
          left ? -details.delta.dx : details.delta.dx,
        ),
        child: SizedBox(
          width: 8,
          child: Center(
            child: Container(width: 1, color: scheme.outlineVariant),
          ),
        ),
      ),
    );
    return SizedBox(
      width: width,
      // 文字区与数据行同宽（W-8）；拖拽条占 8px，落在行尾的留白上。
      child: Row(
        children: [
          if (resizeOnLeft) handle(left: true),
          Expanded(child: child),
          if (resizeOnRight) handle(left: false),
        ],
      ),
    );
  }
}
