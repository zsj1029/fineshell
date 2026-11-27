/// 应用入口与主界面。
///
/// 布局照常见的运维客户端：左边主机列表，右边终端标签页。连接走系统
/// `ssh` + 远端 `fs-agent`（见 docs/agent-architecture.md）。
library;

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'files/file_manager.dart';
import 'hosts/host_list_panel.dart';
import 'monitor/monitor_page.dart';
import 'hosts/host_profile.dart';
import 'session/host_session.dart';
import 'terminal/terminal_screen.dart';

void main() {
  runApp(const FinalShellApp());
}

/// 配置放在系统的应用数据目录下。
String _hostsFile() {
  final base = Platform.environment['APPDATA'] ??
      Platform.environment['XDG_CONFIG_HOME'] ??
      Platform.environment['HOME'] ??
      Directory.current.path;
  return p.join(base, 'FinalShell', 'hosts.json');
}

class FinalShellApp extends StatefulWidget {
  const FinalShellApp({super.key});

  @override
  State<FinalShellApp> createState() => _FinalShellAppState();
}

class _FinalShellAppState extends State<FinalShellApp> {
  late final HostList _hosts = HostList(
    store: HostStore(file: _hostsFile),
  );

  @override
  void dispose() {
    _hosts.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'FinalShell',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorSchemeSeed: const Color(0xFF2472C8),
        useMaterial3: true,
      ),
      home: HomePage(hosts: _hosts),
    );
  }
}

/// 主窗口：左主机列表，右终端。
class HomePage extends StatefulWidget {
  const HomePage({required this.hosts, super.key});

  final HostList hosts;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  /// 当前打开的会话；null 时显示欢迎页。
  HostSession? _session;

  /// 正在连的主机（显示转圈）。
  String? _connectingId;

  /// 连接失败的说明。
  String? _error;

  int _activeTab = 0;

  @override
  void dispose() {
    _session?.dispose();
    super.dispose();
  }

  Future<void> _connect(HostProfile profile) async {
    if (_connectingId != null) return;
    setState(() {
      _connectingId = profile.id;
      _error = null;
    });
    try {
      final session = await HostSession.connect(
        profile.destination,
        agentPath: profile.agentPath,
        port: profile.port,
        privateKeyPath: profile.privateKeyPath,
        onPrompt: _askForSecret,
        // 用上次的会话 id：遥感端那个会话可能还在（应用关掉后守护进程
        // 会继续跑一段宽限期），接回去能拿回原来的终端。
        sessionId: profile.sessionId,
      );
      await session.openTerminal(columns: 110, rows: 32);
      if (!mounted) {
        await session.dispose();
        return;
      }
      await _session?.dispose();
      if (!mounted) return;
      setState(() {
        _session = session;
        _activeTab = 0;
        _connectingId = null;
      });
      widget.hosts.markConnected(profile.id);
      // 记下会话 id，下次重连要用同一个。
      if (profile.sessionId != session.sessionId) {
        widget.hosts.update(profile.copyWith(sessionId: session.sessionId));
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectingId = null;
        _error = '$error';
      });
    }
  }

  /// ssh 需要密码或确认指纹时弹窗。
  Future<String?> _askForSecret(String prompt) async {
    if (!mounted) return null;
    final controller = TextEditingController();
    try {
      return await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('ssh 需要输入'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(prompt, style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                autofocus: true,
                obscureText: true,
                onSubmitted: (value) => Navigator.of(context).pop(value),
                decoration: const InputDecoration(
                  labelText: '密码 / 口令',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(controller.text),
              child: const Text('确定'),
            ),
          ],
        ),
      );
    } finally {
      controller.dispose();
    }
  }

  /// 本地终端：直接在本机起 agent 进程。
  ///
  /// agent 的路径按顺序找：环境变量 FS_AGENT、仓库 build 目录、PATH 里的
  /// fs-agent。找不到时给出明确的构建提示，而不是一个「进程启动失败」。
  Future<void> _openLocalTerminal() async {
    setState(() {
      _connectingId = '__local__';
      _error = null;
    });
    try {
      final session = await HostSession.connectLocal(
        agentExecutable: _localAgentPath(),
      );
      await session.openTerminal(columns: 110, rows: 32);
      if (!mounted) {
        await session.dispose();
        return;
      }
      await _session?.dispose();
      if (!mounted) return;
      setState(() {
        _session = session;
        _activeTab = 0;
        _connectingId = null;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _connectingId = null;
        _error = '打开本地终端失败：$error\n'
            '先执行 dart run tool/build_agent.dart 生成 agent，'
            '或设置环境变量 FS_AGENT 指向它。';
      });
    }
  }

  static String _localAgentPath() {
    final fromEnvironment = Platform.environment['FS_AGENT'];
    if (fromEnvironment != null &&
        fromEnvironment.isNotEmpty &&
        File(fromEnvironment).existsSync()) {
      return fromEnvironment;
    }
    final name = Platform.isWindows ? 'fs-agent.exe' : 'fs-agent';
    for (final candidate in [
      p.join(Directory.current.path, '..', 'build', name),
      p.join(Directory.current.path, 'build', name),
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    return 'fs-agent';
  }

  Future<void> _newHost() async {
    final profile = await showDialog<HostProfile>(
      context: context,
      builder: (_) => const HostFormDialog(),
    );
    if (profile == null) return;
    widget.hosts.add(profile);
  }

  Future<void> _editHost(HostProfile profile) async {
    final updated = await showDialog<HostProfile>(
      context: context,
      builder: (_) => HostFormDialog(initial: profile),
    );
    if (updated == null) return;
    widget.hosts.update(updated);
  }

  Future<void> _deleteHost(HostProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除主机'),
        content: Text('确定删除「${profile.displayName}」？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed ?? false) widget.hosts.remove(profile.id);
  }

  Future<void> _newTerminal() async {
    final session = _session;
    if (session == null) return;
    try {
      await session.openTerminal(columns: 110, rows: 32);
      setState(() => _activeTab = session.terminals.length - 1);
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('开终端失败：$error')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      body: Row(
        children: [
          // ---- 左侧：主机列表 ----
          SizedBox(
            width: 260,
            child: Container(
              color: scheme.surfaceContainerLow,
              child: Column(
                children: [
                  Expanded(
                    child: HostListPanel(
                      hosts: widget.hosts,
                      connectingId: _connectingId,
                      onConnect: _connect,
                      onEdit: _editHost,
                      onDelete: _deleteHost,
                      onNew: _newHost,
                    ),
                  ),
                  if (_error != null)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      color: scheme.errorContainer,
                      child: SelectableText(
                        _error!,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const VerticalDivider(width: 1),
          // ---- 右侧：终端 ----
          Expanded(
            child: _session == null
                ? _Welcome(
                    onNewHost: _newHost,
                    onLocalTerminal: _openLocalTerminal,
                  )
                : _TerminalArea(
                    session: _session!,
                    activeTab: _activeTab,
                    onSelectTab: (index) => setState(() => _activeTab = index),
                    onNewTerminal: _newTerminal,
                    onCloseTerminal: (index) async {
                      final session = _session!;
                      await session.closeTerminal(session.terminals[index]);
                      if (!mounted) return;
                      setState(() {
                        _activeTab = _activeTab.clamp(
                          0,
                          session.terminals.length - 1,
                        );
                      });
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// 没有会话时的欢迎页。
class _Welcome extends StatelessWidget {
  const _Welcome({required this.onNewHost, required this.onLocalTerminal});

  final VoidCallback onNewHost;
  final VoidCallback onLocalTerminal;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.dns_outlined, size: 48, color: scheme.outline),
          const SizedBox(height: 16),
          Text('从左边选一台主机连接', style: TextStyle(color: scheme.onSurfaceVariant)),
          const SizedBox(height: 8),
          Text(
            '远端需要已装好 fs-agent',
            style: TextStyle(fontSize: 12, color: scheme.outline),
          ),
          const SizedBox(height: 20),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              OutlinedButton.icon(
                onPressed: onNewHost,
                icon: const Icon(Icons.add, size: 16),
                label: const Text('新建主机'),
              ),
              const SizedBox(width: 12),
              FilledButton.tonalIcon(
                onPressed: onLocalTerminal,
                icon: const Icon(Icons.terminal, size: 16),
                label: const Text('本地终端'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 终端区：标签条 + 当前终端。
class _TerminalArea extends StatefulWidget {
  const _TerminalArea({
    required this.session,
    required this.activeTab,
    required this.onSelectTab,
    required this.onNewTerminal,
    required this.onCloseTerminal,
  });

  final HostSession session;
  final int activeTab;
  final void Function(int index) onSelectTab;
  final VoidCallback onNewTerminal;
  final Future<void> Function(int index) onCloseTerminal;

  @override
  State<_TerminalArea> createState() => _TerminalAreaState();
}

/// 主区域显示什么。
enum WorkMode { terminal, files, monitor }

class _TerminalAreaState extends State<_TerminalArea> {
  StreamSubscription<void>? _changes;

  WorkMode _mode = WorkMode.terminal;

  @override
  void initState() {
    super.initState();
    _changes = widget.session.changes.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final terminals = session.terminals;
    final scheme = Theme.of(context).colorScheme;

    return Column(
      children: [
        // ---- 标签条 ----
        Container(
          height: 38,
          color: scheme.surfaceContainer,
          child: Row(
            children: [
              for (final mode in WorkMode.values) ...[
                _ModeButton(
                  mode: mode,
                  selected: _mode == mode,
                  onTap: () => setState(() => _mode = mode),
                ),
              ],
              const VerticalDivider(width: 1, indent: 8, endIndent: 8),
              Expanded(
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    for (var i = 0; i < terminals.length; i++)
                      _Tab(
                        label: '终端 ${terminals[i].id}',
                        selected: i == widget.activeTab,
                        onTap: () => widget.onSelectTab(i),
                        onClose: () => widget.onCloseTerminal(i),
                      ),
                  ],
                ),
              ),
              IconButton(
                onPressed: widget.onNewTerminal,
                icon: const Icon(Icons.add, size: 18),
                tooltip: '新终端',
                visualDensity: VisualDensity.compact,
              ),
              const SizedBox(width: 4),
            ],
          ),
        ),
        const Divider(height: 1),
        // ---- 内容区 ----
        Expanded(
          child: switch (_mode) {
            WorkMode.files => FileManagerPage(session: session),
            WorkMode.monitor => MonitorPage(session: session),
            WorkMode.terminal => terminals.isEmpty
              ? Center(
                  child: Text(
                    '还没有终端',
                    style: TextStyle(color: scheme.outline),
                  ),
                )
              : IndexedStack(
                  index: widget.activeTab.clamp(0, terminals.length - 1),
                  children: [
                    for (final terminal in terminals)
                      _TerminalView(terminal: terminal),
                  ],
                ),
          },
        ),
        // ---- 状态栏 ----
        Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          color: scheme.surfaceContainerHigh,
          child: Row(
            children: [
              Icon(
                session.connected ? Icons.circle : Icons.error,
                size: 8,
                color: session.connected ? Colors.green : scheme.error,
              ),
              const SizedBox(width: 6),
              Text(
                session.error ?? session.host,
                style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
              ),
              const Spacer(),
              Text(
                'FinalShell 0.1.0',
                style: TextStyle(fontSize: 11, color: scheme.outline),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 模式切换按钮（终端 / 文件 / 监控）。
class _ModeButton extends StatelessWidget {
  const _ModeButton({
    required this.mode,
    required this.selected,
    required this.onTap,
  });

  final WorkMode mode;
  final bool selected;
  final VoidCallback onTap;

  static const _icons = {
    WorkMode.terminal: Icons.terminal,
    WorkMode.files: Icons.folder_open,
    WorkMode.monitor: Icons.monitor_heart_outlined,
  };

  static const _labels = {
    WorkMode.terminal: '终端',
    WorkMode.files: '文件',
    WorkMode.monitor: '监控',
  };

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected ? scheme.primary.withValues(alpha: 0.15) : null,
          border: Border(
            bottom: BorderSide(
              color: selected ? scheme.primary : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              _icons[mode],
              size: 14,
              color: selected ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 5),
            Text(
              _labels[mode]!,
              style: TextStyle(
                fontSize: 12,
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({
    required this.label,
    required this.selected,
    required this.onTap,
    required this.onClose,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.only(left: 14, right: 2),
        decoration: BoxDecoration(
          color: selected ? scheme.surface : Colors.transparent,
          border: Border(
            bottom: BorderSide(
              color: selected ? scheme.primary : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Row(
          children: [
            Text(label, style: const TextStyle(fontSize: 12)),
            IconButton(
              onPressed: onClose,
              icon: const Icon(Icons.close, size: 13),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
              padding: EdgeInsets.zero,
            ),
          ],
        ),
      ),
    );
  }
}

/// 一个终端：屏幕 + 接上远端。
class _TerminalView extends StatefulWidget {
  const _TerminalView({required this.terminal});

  final SessionTerminal terminal;

  @override
  State<_TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<_TerminalView> {
  final FocusNode _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TerminalScreen(
      terminal: widget.terminal.terminal,
      focusNode: _focus,
      onData: widget.terminal.write,
      onResize: widget.terminal.resize,
    );
  }
}
