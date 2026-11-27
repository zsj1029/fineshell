/// 一次会话：一条可续传的 ssh 连接 + 一个远端会话 + 若干终端标签。
///
/// ## 断线不会丢东西
///
/// 连接断了（Wi-Fi 切换、合盖、NAT 超时），远端的 agent 会话还活着：
/// 终端里跑着的命令、`vim` 里没保存的缓冲、正在下载的文件，都在。
/// 我们重连时只是把管道重新接上去，协议层把断线期间的消息补齐。
///
/// 这要求远端跑的是**会话模式**：
///
/// ```text
/// ssh host -- fs-agent --session <id>
/// ```
///
/// 第一次连接时 `--session` 会拉起常驻的 `--daemon`；之后每次重连都是
/// 接回同一个会话。`id` 由客户端生成并保存，同一台主机重连时复用。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

/// 一台主机的一个会话。
class HostSession {
  HostSession._({
    required this.host,
    required this.sessionId,
    required this.client,
    required Process process,
    required String agentPath,
    required int port,
    required String? privateKeyPath,
    required Future<String?> Function(String prompt)? onPrompt,
  }) : _process = process,
       _agentPath = agentPath,
       _port = port,
       _privateKeyPath = privateKeyPath,
       _onPrompt = onPrompt;

  final String host;

  /// 远端会话的 id。重连时要用同一个。
  final String sessionId;

  /// 当前的客户端。重连时会被换掉，所以不是 final。
  AgentClient client;

  Process _process;

  /// 这个会话里的终端标签。
  final List<SessionTerminal> terminals = <SessionTerminal>[];

  final StreamController<void> _changes = StreamController.broadcast();

  /// 任何需要重画的状态变化（新标签、标签关闭、连接状态）。
  Stream<void> get changes => _changes.stream;

  bool get connected => !client.closed;

  /// 连接状态的一句话说明（重连中、已断开…）。
  String? error;

  /// 正在重连。
  bool reconnecting = false;

  // ---- 重连所需 ----

  final String _agentPath;
  final int _port;
  final String? _privateKeyPath;
  final Future<String?> Function(String prompt)? _onPrompt;

  Timer? _reconnectTimer;
  int _attempt = 0;
  bool _disposed = false;

  /// 连上并握手。
  static Future<HostSession> connect(
    String host, {
    Future<String?> Function(String prompt)? onPrompt,
    String agentPath = 'fs-agent',
    int port = 22,
    String? privateKeyPath,
    String? sessionId,
  }) async {
    final id = sessionId ?? newSessionId();
    final process = await _startSsh(
      host,
      agentPath: agentPath,
      port: port,
      privateKeyPath: privateKeyPath,
      sessionId: id,
    );
    final session = HostSession._(
      host: host,
      sessionId: id,
      client: _clientFor(process),
      process: process,
      agentPath: agentPath,
      port: port,
      privateKeyPath: privateKeyPath,
      onPrompt: onPrompt,
    );

    await session._handshake(onPrompt, first: true);
    return session;
  }

  /// 本地终端：直接在本机起 agent，不走 ssh。
  ///
  /// 除了是常用功能，它也是**整条链路的自检**：同一个协议、同一个渲染器，
  /// 只是传输从 ssh 换成一根管道。
  static Future<HostSession> connectLocal({
    String agentExecutable = 'fs-agent',
    List<String> arguments = const [],
  }) async {
    final process = await Process.start(
      agentExecutable,
      arguments,
      runInShell: false,
    );
    final session = HostSession._(
      host: '本地',
      sessionId: newSessionId(),
      client: _clientFor(process),
      process: process,
      agentPath: agentExecutable,
      port: 22,
      privateKeyPath: null,
      onPrompt: null,
    );
    await session._handshake(null, first: true);
    return session;
  }

  static ProcessStartMode get _startMode => ProcessStartMode.normal;

  /// 把一个子进程（ssh 或本地 agent）当作传输。
  ///
  /// 用 [ChannelLink] 而不是直接对接行：握手、心跳、断线续传都在通道层，
  /// 少了它重连就无从谈起。
  static AgentClient _clientFor(Process process) => AgentClient(
    ChannelLink(
      input: process.stdout.cast<List<int>>(),
      write: (bytes) {
        try {
          process.stdin.add(bytes);
        } on Object {
          // 管道已关。
        }
      },
      close: () => process.kill(),
    ),
  );

  static Future<Process> _startSsh(
    String host, {
    required String agentPath,
    required int port,
    required String? privateKeyPath,
    required String sessionId,
    bool daemon = true,
  }) => Process.start(
    'ssh',
    [
      ...sshArguments(
        destination: host,
        port: port,
        privateKeyPath: privateKeyPath,
      ),
      '--',
      agentPath,
      // 远端不支持守护进程时（Windows），不加 --session：agent 会退回
      // 一次性模式，能用，但断线丢会话。
      if (daemon) ...['--session', sessionId],
    ],
    runInShell: _startMode == ProcessStartMode.normal,
  );

  /// 握手；[first] 为 false 表示重连，不再抛错而是安排重试。
  Future<void> _handshake(
    Future<String?> Function(String prompt)? onPrompt, {
    required bool first,
  }) async {
    // ssh 的 stderr 是认证提示与错误。
    final stderrBuffer = StringBuffer();
    _process.stderr.transform(utf8.decoder).listen((text) {
      stderrBuffer.write(text);
      if (onPrompt != null && _looksLikePrompt(text)) {
        final prompt = stderrBuffer.toString().trim();
        stderrBuffer.clear();
        unawaited(onPrompt(prompt));
      }
    });

    try {
      await client.connect().timeout(const Duration(seconds: 30));
      _attempt = 0;
      reconnecting = false;
      error = null;
      _changes.add(null);
    } on Object catch (failure) {
      error = _friendlyError(failure, stderrBuffer.toString());
      if (first) {
        unawaited(client.close());
        _process.kill();
        rethrow;
      }
      _scheduleReconnect();
      return;
    }

    // 连接断了：安排重连。**终端标签保留**——协议层会补齐断线期间的消息，
    // 远端的进程也还在。
    _process.exitCode.then((_) {
      if (_disposed) return;
      _scheduleReconnect();
    });
  }

  /// 退避重连：1、2、4、8 秒，最长 10 秒，一直重试。
  void _scheduleReconnect() {
    if (_disposed || _reconnectTimer != null) return;
    reconnecting = true;
    error = '连接已断开，正在重连…';
    _changes.add(null);

    final seconds = (1 << _attempt.clamp(0, 3)).clamp(1, 10);
    _attempt++;
    _reconnectTimer = Timer(Duration(seconds: seconds), () async {
      _reconnectTimer = null;
      if (_disposed) return;
      await _reconnect();
    });
  }

  /// 重新接上会话：**只换传输，复用同一条通道**。
  ///
  /// 不能新建 AgentClient：通道的计数、未确认队列、已登记的流都在它
  /// 里面。新建一个会让计数从 0 开始，与服务端对不上，直接被判
  /// mismatch——重连后什么都收不到（实测踩过）。
  Future<void> _reconnect() async {
    if (_disposed) return;
    try {
      _process = await _startSsh(
        host,
        agentPath: _agentPath,
        port: _port,
        privateKeyPath: _privateKeyPath,
        sessionId: sessionId,
      );

      // 重连时也可能要密码（没缓存到 ssh-agent，或指纹变了）。
      final prompt = _onPrompt;
      _process.stderr.transform(utf8.decoder).listen((text) {
        if (prompt != null && _looksLikePrompt(text)) {
          unawaited(prompt(text.trim()));
        }
      });

      // 把新进程的字节接到**同一条**通道上。
      await client.reattach(
        ChannelLink(
          input: _process.stdout.cast<List<int>>(),
          write: (bytes) {
            try {
              _process.stdin.add(bytes);
            } on Object {
              // 管道已关。
            }
          },
          close: () => _process.kill(),
        ),
      ).timeout(const Duration(seconds: 30));

      reconnecting = false;
      error = null;
      _attempt = 0;
      _changes.add(null);
      _process.exitCode.then((_) {
        if (!_disposed) _scheduleReconnect();
      });
    } on Object catch (failure) {
      error = '重连失败（第 $_attempt 次）：$failure';
      _changes.add(null);
      _scheduleReconnect();
    }
  }


  /// 开一个新终端。
  Future<SessionTerminal> openTerminal({
    int columns = 80,
    int rows = 24,
  }) async {
    final terminal = await client.openTerminal(columns: columns, rows: rows);
    final buffer = Terminal();
    final session = SessionTerminal._(
      id: terminals.length + 1,
      remote: terminal,
      terminal: buffer,
      host: host,
    );
    terminals.add(session);
    session._pump();
    _changes.add(null);
    return session;
  }

  Future<void> closeTerminal(SessionTerminal terminal) async {
    terminals.remove(terminal);
    await terminal.close();
    _changes.add(null);
  }

  Future<void> dispose() async {
    _disposed = true;
    _reconnectTimer?.cancel();
    for (final terminal in [...terminals]) {
      await terminal.close();
    }
    terminals.clear();
    await client.close();
    _process.kill();
    await _changes.close();
  }

  /// 连接用的 ssh 参数。
  ///
  /// `-T`：不要终端（二进制安全）。`-e none`：关掉转义处理。保活参数
  /// 让死连接大约 45 秒内被发现。`accept-new` 第一次连接自动记指纹，
  /// 但指纹变了仍然拒绝（这是有意的：变了就该让人看一眼）。
  static List<String> sshArguments({
    required String destination,
    int port = 22,
    String? privateKeyPath,
  }) {
    final arguments = <String>[
      '-T',
      '-e',
      'none',
      '-o',
      'BatchMode=no',
      '-o',
      'ServerAliveInterval=15',
      '-o',
      'ServerAliveCountMax=3',
      '-o',
      'StrictHostKeyChecking=accept-new',
    ];
    if (port != 22) {
      arguments.addAll(['-p', port.toString()]);
    }
    if (privateKeyPath != null && privateKeyPath.isNotEmpty) {
      arguments.addAll(['-i', privateKeyPath]);
    }
    arguments.add(destination);
    return arguments;
  }

  /// 生成会话 id：16 字节十六进制。
  ///
  /// 客户端生成、客户端保存。重连时必须给出同一个，否则守护进程会当成
  /// 另一个会话。
  static String newSessionId() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  static bool _looksLikePrompt(String text) {
    final lower = text.toLowerCase();
    return lower.contains('password:') ||
        lower.contains('passphrase') ||
        lower.contains('are you sure you want to continue connecting');
  }

  static String _friendlyError(Object error, String stderr) {
    final text = stderr.trim();
    if (error is TimeoutException) {
      return '连接超时。${text.isEmpty ? '' : '\n$text'}';
    }
    return text.isEmpty ? '$error' : text;
  }
}

/// 一个终端标签：远端终端 + 本地内核（解析 VT 序列）。
class SessionTerminal {
  SessionTerminal._({
    required this.id,
    required TerminalSession remote,
    required this.terminal,
    required this.host,
  }) : _remote = remote;

  final int id;
  final String host;

  /// xterm 内核：字节进来后由它维护屏幕与回滚。
  final Terminal terminal;

  final TerminalSession _remote;
  StreamSubscription<List<int>>? _subscription;

  final Completer<int> _exited = Completer<int>();

  /// 进程退出时完成。
  Future<int> get exitCode => _exited.future;

  /// agent 推来的终端字节 → 本地内核。
  void _pump() {
    _subscription = _remote.output.listen(
      (data) {
        terminal.write(data);
      },
      onDone: () {
        if (!_exited.isCompleted) _exited.complete(-1);
      },
      onError: (Object error) {
        if (!_exited.isCompleted) _exited.complete(-1);
      },
    );
    unawaited(
      _remote.exitCode.then(
        (code) {
          if (!_exited.isCompleted) _exited.complete(code);
        },
        onError: (Object error) {
          if (!_exited.isCompleted) _exited.complete(-1);
        },
      ),
    );
  }


  /// 用户敲的字 → 远端。
  void write(String data) {
    unawaited(_remote.write(data));
  }

  void resize(int columns, int rows) {
    unawaited(_remote.resize(columns, rows));
  }

  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    try {
      await _remote.kill();
    } on Object {
      // 连接可能已经断了，忽略。
    }
  }
}