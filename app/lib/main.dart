/// 应用入口与主界面。
///
/// 布局照常见的运维客户端：左边主机列表，右边终端标签页。连接走系统
/// `ssh` + 远端 `fs-agent`（见 docs/agent-architecture.md）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'commands/command_panel.dart';
import 'commands/quick_command.dart';
import 'files/file_manager.dart';
import 'hosts/host_form.dart';
import 'hosts/host_list_panel.dart';
import 'monitor/monitor_page.dart';
import 'network/network_panel.dart';
import 'hosts/host_profile.dart';
import 'security/secret_store.dart';
import 'session/agent_binaries.dart';
import 'session/host_session.dart';
import 'session/input_fanout.dart';
import 'session/ssh_secrets.dart';
import 'terminal/command_bar.dart';
import 'terminal/terminal_screen.dart';
import 'ui/codicons.dart';
import 'ui/compact_field.dart';
import 'ui/ide_button.dart';
import 'ui/theme_colors.dart';

/// Windows runner 的窗口关闭通道（见 `windows/runner/flutter_window.cpp`）。
///
/// 默认 runner 在 WM_CLOSE 时直接销毁窗口，Flutter 的 `onExitRequested`
/// 根本不会被调用。runner 现在先发 `close`，等这里清理完再 `destroy`。
const _windowChannel = MethodChannel('fineshell/window');

/// 由当前 `_HomePageState` 注册：关闭前收掉会话。
Future<void> Function()? _windowCloseHandler;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  HostSession.debugLog = _logApp;
  _logApp('app start');
  _windowChannel.setMethodCallHandler((call) async {
    if (call.method != 'close') return;
    try {
      await (_windowCloseHandler?.call() ?? Future<void>.value());
    } finally {
      try {
        await _windowChannel.invokeMethod<void>('destroy');
      } on Object {
        // 窗口可能已经没了。
      }
    }
  });
  final previous = FlutterError.onError;
  FlutterError.onError = (details) {
    (previous ?? FlutterError.presentError).call(details);
    _logFlutterError(details);
  };
  runApp(const FinalShellApp());
}

String _appDataBase() =>
    Platform.environment['APPDATA'] ??
    Platform.environment['XDG_CONFIG_HOME'] ??
    Platform.environment['HOME'] ??
    Directory.current.path;

/// 追加写应用数据目录下的日志；超过 512 KiB 重来。
void _appendLog(String name, String text) {
  final file = File(p.join(_appDataBase(), 'FinalShell', name));
  file.parent.createSync(recursive: true);
  if (file.existsSync() && file.lengthSync() > 512 * 1024) {
    file.deleteSync();
  }
  file.writeAsStringSync(text, mode: FileMode.append, flush: true);
}

/// 连接/退出路径的简短事件日志：`%APPDATA%\FinalShell\app.log`。
void _logApp(String message) {
  try {
    _appendLog('app.log', '${DateTime.now().toIso8601String()} $message\n');
  } on Object {
    // 日志写不了不影响界面。
  }
}

/// 框架级错误（build/layout/断言）的完整堆栈写到应用数据目录。
///
/// 红屏只显示一句话，没有堆栈；复现 `_dependents.isEmpty` 这类框架断言时，
/// 这个文件是唯一能看出是哪个 widget / InheritedElement 的地方。
void _logFlutterError(FlutterErrorDetails details) {
  try {
    _appendLog(
      'flutter-errors.log',
      '==== ${DateTime.now().toIso8601String()} ====\n'
          '${details.exceptionAsString()}\n'
          '${details.stack ?? ''}\n\n',
    );
  } on Object {
    // 日志写不了不影响界面。
  }
}

/// 关闭第 [closed] 个标签后，活动标签应该是哪一个。
///
/// - 关掉最后一个（[remaining] 为 0）时回到 0；
/// - 关掉当前标签之前的，后面的索引整体前移；
/// - 其余情况 clamp 到新的最后一个，避免越界。
int activeTabAfterClose({
  required int active,
  required int closed,
  required int remaining,
}) {
  if (remaining <= 0) return 0;
  var next = active;
  if (closed < next) next -= 1;
  return next.clamp(0, remaining - 1);
}

/// 快捷命令放在同一个数据目录下。
String _commandsFile() {
  final base =
      Platform.environment['APPDATA'] ??
      Platform.environment['XDG_CONFIG_HOME'] ??
      Platform.environment['HOME'] ??
      Directory.current.path;
  return p.join(base, 'FinalShell', 'commands.json');
}

/// 配置放在系统的应用数据目录下。
String _hostsFile() {
  final base =
      Platform.environment['APPDATA'] ??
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
  late final HostList _hosts = HostList(store: HostStore(file: _hostsFile));

  @override
  void dispose() {
    _hosts.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'fineshell',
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

  /// 这次连接/本地终端的取消信号；点“取消”时完成它。
  ConnectCancelToken? _connectCancel;

  /// 连接失败的说明。
  String? _error;

  /// 本机钥匙串：保存的主机密码在这里，不进主机配置。
  late final SecretStore _secrets = systemSecretStore(_appDataBase());

  /// 本次连接保存的密码（有就先用它，不再弹窗）。
  String? _savedPassword;

  /// 本次连接正在使用这个密码对应的主机 id。
  String? _secretHostId;

  /// 本次连接已经问过的提示。同一提示再问一次，说明上一次的答案被拒。
  final Set<String> _askedPrompts = {};

  int _activeTab = 0;

  /// 快捷命令：全应用一份，切换主机时保留。
  late final QuickCommandList _commands = QuickCommandList(
    store: QuickCommandStore(file: _commandsFile),

    /// 关窗口时先把远端会话结束掉，再让应用退出。
    ///
    /// Windows 上由 runner 的 `fineshell/window` 通道触发（见
    /// `windows/runner/flutter_window.cpp`）——默认 runner 会直接销毁窗口，
    /// 引擎的退出请求根本到不了这里。`onExitRequested` 只作为其他平台/引擎
    /// 自己发退出请求时的兜底。
  );
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _windowCloseHandler = _shutdownForWindowClose;
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        _logApp('exit requested');
        await _shutdownForWindowClose();
        return AppExitResponse.exit;
      },
    );
  }

  /// 关窗口前收掉远端会话；最多等 3 秒，网络卡住也不能让窗口关不掉。
  Future<void> _shutdownForWindowClose() async {
    _logApp('window close requested');
    _connectCancel?.cancel();
    final session = _session;
    _session = null;
    await session?.dispose().timeout(
      const Duration(seconds: 3),
      onTimeout: () => _logApp('window close dispose timeout'),
    );
    _logApp('window close cleanup done');
  }

  @override
  void dispose() {
    _logApp('home dispose');
    _windowCloseHandler = null;
    _connectCancel?.cancel();
    _lifecycle.dispose();
    _session?.dispose();
    _commands.dispose();
    super.dispose();
  }

  /// 连接中/打开本地终端时点取消：立刻收起转圈，ssh 进程由 token 杀掉。
  void _cancelConnecting() {
    _connectCancel?.cancel();
    _connectCancel = null;
    if (!mounted) return;
    setState(() {
      _connectingId = null;
      _error = null;
    });
  }

  /// 切会话前把焦点从旧终端上拿开。
  ///
  /// 主要是交互考虑：连接/弹窗期间旧终端不该继续接收键盘。也顺带避免
  /// 旧终端带着焦点和输入法连接被整块替换。
  void _clearTerminalFocus() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus != null) focus.unfocus();
  }

  Future<void> _connect(HostProfile profile) async {
    if (_connectingId != null) return;
    _clearTerminalFocus();
    final cancel = ConnectCancelToken();
    _connectCancel = cancel;
    setState(() {
      _connectingId = profile.id;
      _error = null;
    });
    // 有保存的密码就直接用。不区分登录方式：即使「跟随 ssh 配置」，
    // ssh 也可能因为主机要求而询问密码。
    _askedPrompts.clear();
    _secretHostId = profile.id;
    _savedPassword = await _readSavedPassword(profile.id);
    HostSession? session;
    var adopted = false;
    // 新会话 id 先落盘：万一连接中途失败、或应用被强杀，下一次连接
    // 能用它把遗留的守护进程清掉。它只用于清理，不用来恢复会话。
    final previousSessionId = profile.lastSessionId;
    final nextSessionId = HostSession.newSessionId();
    widget.hosts.update(profile.copyWith(lastSessionId: nextSessionId));
    try {
      final next = await HostSession.connect(
        profile.destination,
        port: profile.port,
        privateKeyPath: profile.privateKeyPath,
        auth: profile.auth,
        onPrompt: _askForSecret,
        // 每次连接都是新会话。远端没有 agent 时先自动上传；开发时可以用
        // FS_REMOTE_AGENT 指到手动放上去的二进制。
        binaries: const AssetAgentBinaries(),
        agentOverride: Platform.environment['FS_REMOTE_AGENT'],
        cancel: cancel,
        sessionId: nextSessionId,
        cleanupSessionId: previousSessionId,
      );
      session = next;
      // 用户刚点了取消：连接可能已经完成，也不能把它留下。
      if (cancel.isCancelled) {
        await next.dispose();
        return;
      }
      await next.openTerminal(columns: 110, rows: 32);
      if (!mounted || cancel.isCancelled) {
        await next.dispose();
        return;
      }
      await _session?.dispose();
      if (!mounted || cancel.isCancelled) {
        await next.dispose();
        return;
      }
      setState(() {
        _session = next;
        _activeTab = 0;
        _connectingId = null;
      });
      adopted = true;
      widget.hosts.markConnected(profile.id);
    } on Object catch (error) {
      // 握手成功但后续失败（比如开终端）时，新会话不能留在远端。
      if (!adopted) await session?.dispose();
      // 用户点了取消：这不是错误，转圈已经收起来了。
      if (cancel.isCancelled) return;
      if (!mounted) return;
      setState(() {
        _connectingId = null;
        _error = _friendlyConnectError(error);
      });
    } finally {
      if (identical(_connectCancel, cancel)) _connectCancel = null;
    }
  }

  /// 把底层超时异常换成能看懂的提示（旧构建会直接显示
  /// `TimeoutException ... Future not completed`）。
  static String _friendlyConnectError(Object error) {
    if (error is TimeoutException) {
      final detail = error.message?.trim();
      return detail == null || detail.isEmpty
          ? '连接超时：远端没有在预期时间内响应。'
          : '连接超时：$detail';
    }
    return '$error';
  }

  /// ssh 需要密码或确认指纹时弹窗。
  ///
  /// **不要**在这里建 `TextEditingController` 再在 `showDialog` 返回后
  /// dispose：`showDialog` 的 Future 在路由 pop 时就完成，退场动画期间
  /// TextField 还会重建一次，那时 controller 已经 dispose，会连锁触发
  /// `TextEditingController was used after being disposed` 和框架的
  /// `_dependents.isEmpty` 断言。用局部变量接输入值，生命周期交给
  /// TextField 自己管。
  Future<String?> _askForSecret(String prompt) async {
    if (!mounted) return null;
    final keepable = keepablePrompt(prompt);
    // 同一提示再问一次，说明上一次的答案被拒（ssh 的 retry）。
    final retry = keepable && !_askedPrompts.add(prompt);
    final saved = _savedPassword;
    if (keepable && saved != null) {
      if (!retry) return saved;
      // 保存的密码被拒：删掉，改成问用户。
      _savedPassword = null;
      unawaited(_forgetSavedPassword());
    }
    if (!keepable) _askedPrompts.add(prompt);

    final answer = await showDialog<({String value, bool remember})>(
      context: context,
      builder: (_) => _SecretPromptDialog(
        prompt: prompt,
        canSave: keepable && _secrets.available,
      ),
    );
    if (answer == null) return null;
    if (answer.remember && keepable && _secretHostId != null) {
      unawaited(_savePassword(_secretHostId!, answer.value));
    }
    return answer.value;
  }

  /// 读保存的密码；钥匙串出错当作没有（不阻塞连接）。
  Future<String?> _readSavedPassword(String hostId) async {
    try {
      return await _secrets.read(hostSecretId(hostId));
    } on Object {
      return null;
    }
  }

  Future<bool> _hasSavedPassword(String hostId) async =>
      await _readSavedPassword(hostId) != null;

  Future<void> _savePassword(String hostId, String password) async {
    try {
      await _secrets.write(hostSecretId(hostId), password);
    } on Object catch (error) {
      _showMessage('密码没有保存：$error');
    }
  }

  Future<void> _forgetSavedPassword() async {
    final hostId = _secretHostId;
    if (hostId == null) return;
    try {
      await _secrets.delete(hostSecretId(hostId));
    } on Object {
      // 删不掉就下次再删。
    }
  }

  void _showMessage(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// 表单保存后处理密码：新的写进钥匙串，取消勾选的删掉。
  Future<void> _applyPassword(HostFormResult result) async {
    final id = hostSecretId(result.profile.id);
    try {
      if (result.clearPassword) await _secrets.delete(id);
      final password = result.password;
      if (password != null && password.isNotEmpty) {
        await _secrets.write(id, password);
      }
    } on Object catch (error) {
      _showMessage('密码没有保存：$error');
    }
  }

  /// 本地终端：直接在本机起 agent 进程。
  ///
  /// agent 的路径按顺序找：环境变量 FS_AGENT、仓库 build 目录、PATH 里的
  /// fs-agent。找不到时给出明确的构建提示，而不是一个「进程启动失败」。
  Future<void> _openLocalTerminal() async {
    _clearTerminalFocus();
    final cancel = ConnectCancelToken();
    _connectCancel = cancel;
    setState(() {
      _connectingId = '__local__';
      _error = null;
    });
    HostSession? session;
    var adopted = false;
    try {
      final next = await HostSession.connectLocal(
        agentExecutable: await _localAgentPath(),
        cancel: cancel,
      );
      session = next;
      if (cancel.isCancelled) {
        await next.dispose();
        return;
      }
      await next.openTerminal(columns: 110, rows: 32);
      if (!mounted || cancel.isCancelled) {
        await next.dispose();
        return;
      }
      await _session?.dispose();
      if (!mounted || cancel.isCancelled) {
        await next.dispose();
        return;
      }
      setState(() {
        _session = next;
        _activeTab = 0;
        _connectingId = null;
      });
      adopted = true;
    } on Object catch (error) {
      if (!adopted) await session?.dispose();
      if (cancel.isCancelled) return;
      if (!mounted) return;
      setState(() {
        _connectingId = null;
        _error =
            '打开本地终端失败：${_friendlyConnectError(error)}\n'
            '本地 agent 打包在应用资源里；开发时先运行 '
            'packages/fs_agent 的 build_agent.dart，再运行 '
            'app/tool/collect_agents.dart，或用 FS_AGENT 指定可执行文件。';
      });
    } finally {
      if (identical(_connectCancel, cancel)) _connectCancel = null;
    }
  }

  static Future<String> _localAgentPath() async {
    final fromEnvironment = Platform.environment['FS_AGENT'];
    if (fromEnvironment != null &&
        fromEnvironment.isNotEmpty &&
        File(fromEnvironment).existsSync()) {
      return fromEnvironment;
    }
    try {
      // 打包进资源的本机 agent：第一次用的时候落到用户数据目录，
      // 之后直接执行（Process.start 不能从 Flutter 资源里跑）。
      return await const AssetAgentBinaries().ensureLocalAgent();
    } on Object {
      // 开发环境里资源可能还没收集：让 Process.start 去 PATH 里找，
      // 失败时上面的错误提示会说明怎么生成。
      return Platform.isWindows ? 'fs-agent.exe' : 'fs-agent';
    }
  }

  Future<void> _newHost() async {
    final result = await showHostForm(
      context,
      secretsAvailable: _secrets.available,
    );
    if (result == null) return;
    widget.hosts.add(result.profile);
    await _applyPassword(result);
  }

  Future<void> _editHost(HostProfile profile) async {
    final hasSaved = await _hasSavedPassword(profile.id);
    if (!mounted) return;
    final result = await showHostForm(
      context,
      initial: profile,
      hasSavedPassword: hasSaved,
      secretsAvailable: _secrets.available,
    );
    if (result == null) return;
    widget.hosts.update(result.profile);
    await _applyPassword(result);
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
    if (confirmed ?? false) {
      widget.hosts.remove(profile.id);
      // 主机没了，它保存的密码也不该留着。
      try {
        await _secrets.delete(hostSecretId(profile.id));
      } on Object {
        // 删不掉不影响删除主机。
      }
    }
  }

  Future<void> _newTerminal() async {
    final session = _session;
    if (session == null) return;
    try {
      await session.openTerminal(columns: 110, rows: 32);
      setState(() => _activeTab = session.terminals.length - 1);
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('开终端失败：$error')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        children: [
          // ---- 左侧：主机列表 ----
          SizedBox(
            width: 260,
            child: Container(
              color: themeColors['sideBar.background'],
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
                  // 连接中：给一个明确的取消入口，不用干等超时。
                  if (_connectingId != null)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      color: themeColors['statusBar.background'],
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _connectingId == '__local__'
                                  ? '正在打开本地终端…'
                                  : '正在连接…',
                              style: TextStyle(
                                fontSize: 11,
                                color: themeColors['statusBar.foreground'],
                              ),
                            ),
                          ),
                          IdeButton(
                            label: '取消',
                            secondary: true,
                            onPressed: _cancelConnecting,
                          ),
                        ],
                      ),
                    ),
                  if (_error != null)
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      color: themeColors['sideBar.background'],
                      child: SelectableText(
                        _error!,
                        style: TextStyle(
                          fontSize: 11,
                          color: themeColors['errorForeground'],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          VerticalDivider(width: 1, color: themeColors['sideBar.border']),
          // ---- 右侧：终端 ----
          Expanded(
            child: _session == null
                ? _Welcome(
                    onNewHost: _newHost,
                    onLocalTerminal: _openLocalTerminal,
                  )
                : _TerminalArea(
                    // 换会话（切主机 / 重新连接）时整个区域重建：
                    // 否则旧 State 还在监听旧 session.changes，监控页和
                    // 文件页也会把新 session 当成旧的在用。
                    key: ValueKey(_session!.sessionId),
                    session: _session!,
                    commands: _commands,
                    activeTab: _activeTab,
                    onSelectTab: (index) => setState(() => _activeTab = index),
                    onNewTerminal: _newTerminal,
                    onCloseTerminal: (index) async {
                      final session = _session!;
                      if (index < 0 || index >= session.terminals.length) {
                        return;
                      }
                      await session.closeTerminal(session.terminals[index]);
                      if (!mounted || !identical(_session, session)) return;
                      setState(() {
                        _activeTab = activeTabAfterClose(
                          active: _activeTab,
                          closed: index,
                          remaining: session.terminals.length,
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
            '首次连接会自动上传远端 agent，不需要手动安装',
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
    required this.commands,
    required this.activeTab,
    required this.onSelectTab,
    required this.onNewTerminal,
    required this.onCloseTerminal,
    super.key,
  });

  final HostSession session;
  final QuickCommandList commands;
  final int activeTab;
  final void Function(int index) onSelectTab;
  final VoidCallback onNewTerminal;
  final Future<void> Function(int index) onCloseTerminal;

  @override
  State<_TerminalArea> createState() => _TerminalAreaState();
}

/// 主区域显示什么。
enum WorkMode { terminal, commands, files, monitor, network }

class _TerminalAreaState extends State<_TerminalArea> {
  StreamSubscription<void>? _changes;

  WorkMode _mode = WorkMode.terminal;

  /// 同步输入：开启时，敲的内容发给会话里的所有终端。
  bool _syncInput = false;

  /// 来自某个终端的输入（键盘、粘贴、命令栏）。同步开启时扇出到所有终端。
  void _writeFrom(SessionTerminal source, String data) {
    fanOutInput<SessionTerminal>(
      source: source,
      all: widget.session.terminals,
      sync: _syncInput,
      write: (target) => target.write(data),
    );
  }

  /// 快捷命令：发到当前终端，然后切回终端看结果。
  void _runCommand(String command) {
    final terminals = widget.session.terminals;
    if (terminals.isEmpty) return;
    final index = widget.activeTab < terminals.length
        ? widget.activeTab
        : terminals.length - 1;
    _writeFrom(terminals[index], '$command\r');
    setState(() => _mode = WorkMode.terminal);
  }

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

    return Column(
      children: [
        // ---- 标签条 ----
        Container(
          height: 35,
          color: themeColors['editorGroupHeader.tabsBackground'],
          child: Row(
            children: [
              for (final mode in WorkMode.values) ...[
                _ModeButton(
                  mode: mode,
                  selected: _mode == mode,
                  onTap: () => setState(() => _mode = mode),
                ),
              ],
              const SizedBox(width: 6),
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
              IdeButton(
                label: '',
                icon: Codicons.add,
                secondary: true,
                onPressed: widget.onNewTerminal,
              ),
              const SizedBox(width: 6),
              IdeButton(
                label: _syncInput ? '同步输入：开' : '同步输入：关',
                icon: Codicons.sync,
                secondary: !_syncInput,
                onPressed: () => setState(() => _syncInput = !_syncInput),
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
        Container(height: 1, color: themeColors['editorGroup.border']),
        // ---- 内容区 ----
        Expanded(
          child: switch (_mode) {
            WorkMode.commands => CommandPanel(
              commands: widget.commands,
              onRun: _runCommand,
            ),
            WorkMode.files => FileManagerPage(session: session),
            WorkMode.monitor => MonitorPage(session: session),
            WorkMode.network => NetworkPanel(session: session),
            WorkMode.terminal =>
              terminals.isEmpty
                  ? Center(
                      child: Text(
                        '还没有终端',
                        style: TextStyle(
                          color: themeColors['descriptionForeground'],
                        ),
                      ),
                    )
                  : IndexedStack(
                      index: widget.activeTab.clamp(0, terminals.length - 1),
                      children: [
                        for (final terminal in terminals)
                          _TerminalView(
                            key: ValueKey(terminal.id),
                            terminal: terminal,
                            onWrite: (data) => _writeFrom(terminal, data),
                            loadHistory: () async {
                              final snapshot =
                                  await widget.session.client.history();
                              return snapshot.commands;
                            },
                          ),
                      ],
                    ),
          },
        ),
        // ---- 状态栏 ----
        Container(
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          color: themeColors['statusBar.background'],
          child: Row(
            children: [
              Icon(
                session.connected ? Icons.circle : Icons.error,
                size: 8,
                color: session.connected
                    ? Colors.green
                    : themeColors['errorForeground'],
              ),
              const SizedBox(width: 6),
              Text(
                session.error ?? session.host,
                style: TextStyle(
                  fontSize: 11,
                  color: themeColors['statusBar.foreground'],
                ),
              ),
              if (_syncInput) ...[
                const SizedBox(width: 12),
                Text(
                  '同步输入中（${terminals.length} 个终端）',
                  style: TextStyle(
                    fontSize: 11,
                    color: themeColors['statusBar.foreground'],
                  ),
                ),
              ],
              const Spacer(),
              Text(
                'fineshell 0.1.0 · ',
                style: TextStyle(
                  fontSize: 11,
                  color: themeColors['statusBar.foreground'],
                ),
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
    WorkMode.commands: Icons.bolt,
    WorkMode.files: Icons.folder_open,
    WorkMode.monitor: Icons.monitor_heart_outlined,
    WorkMode.network: Icons.hub_outlined,
  };

  static const _labels = {
    WorkMode.terminal: '终端',
    WorkMode.commands: '命令',
    WorkMode.files: '文件',
    WorkMode.monitor: '监控',
    WorkMode.network: '网络',
  };

  @override
  Widget build(BuildContext context) {
    final active = themeColors['tab.activeForeground'];
    final inactive = themeColors['tab.inactiveForeground'];
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: selected
              ? themeColors['tab.activeBackground']
              : themeColors['tab.inactiveBackground'],
          border: Border(
            bottom: BorderSide(
              color: selected ? themeColors['focusBorder'] : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_icons[mode], size: 14, color: selected ? active : inactive),
            const SizedBox(width: 5),
            Text(
              _labels[mode]!,
              style: TextStyle(
                fontSize: 12,
                color: selected ? active : inactive,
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
    final active = themeColors['tab.activeForeground'];
    final inactive = themeColors['tab.inactiveForeground'];
    return InkWell(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.only(left: 14, right: 2),
        decoration: BoxDecoration(
          color: selected
              ? themeColors['tab.activeBackground']
              : themeColors['tab.inactiveBackground'],
          border: Border(
            top: BorderSide(
              color: selected
                  ? themeColors['tab.activeBorderTop']
                  : Colors.transparent,
              width: 1,
            ),
            right: BorderSide(color: themeColors['tab.border']),
          ),
        ),
        child: Row(
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: selected ? active : inactive,
              ),
            ),
            IdeButton(
              label: '',
              icon: Codicons.close,
              padding: const EdgeInsets.all(2),
              onPressed: onClose,
            ),
          ],
        ),
      ),
    );
  }
}

/// 一个终端：屏幕 + 接上远端。
class _TerminalView extends StatefulWidget {
  const _TerminalView({
    required this.terminal,
    required this.onWrite,
    this.loadHistory,
    super.key,
  });

  final SessionTerminal terminal;

  /// 这个终端的输入去哪：由终端区决定（同步开启时会扇出）。
  final void Function(String data) onWrite;

  /// 从远端主机读 shell 历史（命令输入栏的「历史」按钮用）。
  final Future<List<String>> Function()? loadHistory;

  @override
  State<_TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<_TerminalView> {
  final FocusNode _focus = FocusNode();

  /// 用来在命令输入栏提交时，在终端的缩略图上标出这一行。
  final GlobalKey<TerminalScreenState> _screenKey = GlobalKey();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: TerminalScreen(
            key: _screenKey,
            terminal: widget.terminal.terminal,
            focusNode: _focus,
            onData: widget.onWrite,
            onResize: widget.terminal.resize,
          ),
        ),
        CommandBar(
          onSubmit: (data) {
            // 只把命令本身记进标记（去掉结尾的回车）。
            var command = data;
            while (command.isNotEmpty &&
                (command.codeUnitAt(command.length - 1) == 13 ||
                    command.codeUnitAt(command.length - 1) == 10)) {
              command = command.substring(0, command.length - 1);
            }
            _screenKey.currentState?.noteCommandLine(command);
            widget.onWrite(data);
          },
          terminalFocus: _focus,
          loadHistory: widget.loadHistory,
        ),
      ],
    );
  }
}

/// ssh 要密码/口令时的紧凑对话框（BaoCode 样式）。
///
/// 返回值里的 `remember` 表示用户勾了「保存密码」。
class _SecretPromptDialog extends StatefulWidget {
  const _SecretPromptDialog({required this.prompt, required this.canSave});

  final String prompt;
  final bool canSave;

  @override
  State<_SecretPromptDialog> createState() => _SecretPromptDialogState();
}

class _SecretPromptDialogState extends State<_SecretPromptDialog> {
  final TextEditingController _value = TextEditingController();
  bool _remember = false;
  bool _show = false;

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _submit() =>
      Navigator.of(context)
          .pop((value: _value.text, remember: widget.canSave && _remember));

  @override
  Widget build(BuildContext context) {
    // 对话框路由不在 Scaffold 的 Material 之下，输入框需要一层透明 Material。
    return Material(
      type: MaterialType.transparency,
      child: Center(
        child: Container(
          width: 380,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: BoxDecoration(
            color: themeColors['editorWidget.background'],
            border: Border.all(color: themeColors['widget.border']),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    'ssh 需要输入',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: themeColors['foreground'],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                widget.prompt,
                style: TextStyle(
                  fontSize: 11.5,
                  color: themeColors['descriptionForeground'],
                ),
              ),
              const SizedBox(height: 8),
              CompactField(
                controller: _value,
                hint: '密码 / 口令',
                obscure: !_show,
                autofocus: true,
                onSubmitted: (_) => _submit(),
                suffix: IdeButton(
                  label: _show ? '隐藏' : '显示',
                  secondary: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  onPressed: () => setState(() => _show = !_show),
                ),
              ),
              if (widget.canSave) ...[
                const SizedBox(height: 8),
                CompactCheckbox(
                  value: _remember,
                  onChanged: (value) => setState(() => _remember = value),
                  label: '保存密码（加密保存在本机）',
                ),
              ],
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  IdeButton(
                    label: '取消',
                    secondary: true,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  const SizedBox(width: 8),
                  IdeButton(label: '确定', onPressed: _submit),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
