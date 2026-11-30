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
/// 接回同一个会话。`id` 由客户端生成，**只在本次应用运行期间复用**：
/// 应用重启后是新会话（原因见 docs/agent-architecture.md）。
///
/// 远端没有 agent 时会先自动上传（见 `AgentBootstrap`），用户不需要配置
/// 路径，也不需要手动 scp。
library;

// 构造函数的命名参数用公开名（agentOverride），字段是私有的
// （_agentOverride）；initializing formals 会把参数名变成私有名，
// 跨库调用方就用不了，所以这里不用它。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

import '../hosts/auth_method.dart' show AuthMethod;
import 'ssh_askpass.dart';

/// 一次“连接中”的取消信号。
///
/// UI 在转圈时把它交给 [HostSession.connect]；用户点取消就完成它，
/// ssh 进程会被杀掉，connect 以失败收场（UI 看到 [isCancelled] 后
/// 不把它当错误显示）。
class ConnectCancelToken {
  final Completer<void> _done = Completer<void>();

  bool get isCancelled => _done.isCompleted;

  Future<void> get cancelled => _done.future;

  void cancel() {
    if (!_done.isCompleted) _done.complete();
  }
}

/// 一台主机的一个会话。
class HostSession {
  /// 退出路径的诊断日志；应用启动时指向应用到文件。只记录状态，不碰业务。
  static void Function(String message)? debugLog;

  HostSession._({
    required this.host,
    required this.sessionId,
    required this.client,
    required Process process,
    required String? agentOverride,
    required AgentBinaries? binaries,
    required Duration grace,
    required StringBuffer stderr,
    required int port,
    required String? privateKeyPath,
    required AuthMethod auth,
    required Future<String?> Function(String prompt)? onPrompt,
    required SshAskpass? askpass,
    required AskpassRun? askpassRun,
  }) : _process = process,
       _agentOverride = agentOverride,
       _binaries = binaries,
       _grace = grace,
       _stderr = stderr,
       _port = port,
       _privateKeyPath = privateKeyPath,
       _auth = auth,
       _onPrompt = onPrompt,
       _askpass = askpass,
       _askpassRun = askpassRun {
    // 通道永久结束（FS-GONE、mismatch、overflow）时立刻把状态改成
    // “会话已结束”，不用等下一次重拨才发现。正常的链路断开不会结束
    // 通道，所以这里不会被网络抖动触发。
    unawaited(
      client.ended.then((_) {
        if (!_disposed) _remoteSessionEnded();
      }),
    );
  }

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

  /// 现在是否真的连着：通道还在但传输断了时，状态栏不该显示绿色。
  bool get connected => !client.closed && client.linked && !_sessionEnded;

  /// 连接状态的一句话说明（重连中、已断开…）。
  String? error;

  /// 正在重连。
  bool reconnecting = false;

  // ---- 重连所需 ----

  /// 调试用的远端 agent 路径；非空时跳过自动部署，直接执行它。
  final String? _agentOverride;

  /// 应用携带的 agent 构建；null 时退回直接执行 `fs-agent`。
  final AgentBinaries? _binaries;

  /// 断线后远端会话保留多久。
  final Duration _grace;

  /// 当前 ssh 进程的 stderr（认证错误、远端启动失败）。
  final StringBuffer _stderr;

  final int _port;
  final String? _privateKeyPath;
  final AuthMethod _auth;
  final Future<String?> Function(String prompt)? _onPrompt;

  /// ssh 认证问答的脚本；本地终端没有。
  final SshAskpass? _askpass;

  /// 当前这条 ssh 连接对应的问答目录。
  AskpassRun? _askpassRun;

  Timer? _reconnectTimer;
  int _attempt = 0;
  bool _disposed = false;

  /// 正在拨号（ssh + 探测/上传 + 握手）。旧进程迟到的 exitCode 回调不能
  /// 在这期间再排一次拨号，否则两条 ssh 会同时跑，后一条把前一条覆盖掉。
  bool _dialing = false;

  /// 远端会话已经没了（宽限期过了、被结束、或被别的客户端接管）。
  /// 置位后不再重拨：同一个 id 接不回来，得由用户重新连接（新会话）。
  bool _sessionEnded = false;

  /// 连上并握手。
  ///
  /// [binaries] 非空且 [agentOverride] 为空时走自动部署：探测平台、缺失
  /// 就上传，然后启动会话桥。否则直接执行 [agentOverride]（默认
  /// `fs-agent`，要求它在远端 PATH 里）。
  static Future<HostSession> connect(
    String host, {
    Future<String?> Function(String prompt)? onPrompt,
    AgentBinaries? binaries,
    String? agentOverride,
    Duration grace = const Duration(hours: 3),
    int port = 22,
    String? privateKeyPath,
    AuthMethod auth = AuthMethod.sshConfig,
    ConnectCancelToken? cancel,
    String? sessionId,
    String? cleanupSessionId,
  }) async {
    // 每次应用启动都是新会话：不跨进程复用旧 id（旧通道的计数对不上，
    // 会判 mismatch，见 docs/agent-architecture.md）。sessionId 只用来让
    // 调用方提前知道 id（方便记录清理目标），不是复用。
    final id = sessionId ?? newSessionId();
    // 有 UI 可以问才装 askpass；没有的话密码认证本来也无法完成。
    final askpass = onPrompt == null ? null : SshAskpass();
    final stderr = StringBuffer();
    final (Process, AskpassRun?, Stream<List<int>>) dialed;
    try {
      dialed = await _dial(
        host: host,
        sessionId: id,
        port: port,
        privateKeyPath: privateKeyPath,
        auth: auth,
        askpass: askpass,
        prompter: _prompterFor(onPrompt),
        binaries: binaries,
        agentOverride: agentOverride,
        grace: grace,
        resume: false,
        stderr: stderr,
        cancel: cancel,
        cleanupSessionId: cleanupSessionId,
      );
    } on Object {
      // 会话没建起来，askpass 的临时目录也要收掉。
      await askpass?.dispose();
      rethrow;
    }
    final (process, askpassRun, input) = dialed;

    final session = HostSession._(
      host: host,
      sessionId: id,
      client: _clientFor(process, input: input, askpass: askpassRun),
      process: process,
      agentOverride: agentOverride,
      binaries: binaries,
      grace: grace,
      stderr: stderr,
      port: port,
      privateKeyPath: privateKeyPath,
      auth: auth,
      onPrompt: onPrompt,
      askpass: askpass,
      askpassRun: askpassRun,
    );

    try {
      await session._handshake(first: true, cancel: cancel);
    } on Object {
      // 握手失败：把 askpass、状态流、进程一起收掉，别留孤儿。
      await session.dispose();
      rethrow;
    }
    return session;
  }

  /// 本地终端：直接在本机起 agent，不走 ssh。
  ///
  /// 除了是常用功能，它也是**整条链路的自检**：同一个协议、同一个渲染器，
  /// 只是传输从 ssh 换成一根管道。
  static Future<HostSession> connectLocal({
    String agentExecutable = 'fs-agent',
    List<String> arguments = const [],
    ConnectCancelToken? cancel,
  }) async {
    final process = await Process.start(
      agentExecutable,
      arguments,
      runInShell: false,
    );
    // 本地进程通常秒开；取消时同样杀掉，别留一个孤儿 agent。
    unawaited(cancel?.cancelled.then((_) => process.kill()));
    final session = HostSession._(
      host: '本地',
      sessionId: newSessionId(),
      client: _clientFor(process),
      process: process,
      agentOverride: agentExecutable,
      binaries: null,
      grace: const Duration(hours: 3),
      stderr: StringBuffer(),
      port: 22,
      privateKeyPath: null,
      auth: AuthMethod.sshConfig,
      onPrompt: null,
      askpass: null,
      askpassRun: null,
    );
    try {
      await session._handshake(first: true, cancel: cancel);
    } on Object {
      // 握手失败：把 askpass、状态流、进程一起收掉，别留孤儿。
      await session.dispose();
      rethrow;
    }
    return session;
  }

  /// 连接 + 握手的总时限。局域网里通常一两秒；只有 askpass 正在等用户
  /// 输入密码时暂停计时，不会让「输密码」占用这段预算。
  static const _connectTimeout = Duration(seconds: 20);

  /// 在 [_connectTimeout] 内完成 [work]；用户正在输入密码时不走表。
  ///
  /// [cancel] 完成时立即结束——只杀 ssh 进程不够：可续传通道不会因为
  /// 链路断开而结束，等待中的握手请求会一直挂到超时。
  Future<T> _withConnectTimeout<T>(
    Future<T> work, {
    ConnectCancelToken? cancel,
  }) {
    final done = Completer<T>();
    Timer? deadline;
    Timer? watch;

    void arm() {
      deadline?.cancel();
      deadline = Timer(_connectTimeout, () {
        if (!done.isCompleted) {
          done.completeError(TimeoutException('连接超时', _connectTimeout));
        }
      });
    }

    arm();
    unawaited(
      cancel?.cancelled.then((_) {
        if (!done.isCompleted) done.completeError(StateError('已取消连接'));
      }),
    );
    watch = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (_askpassRun?.waiting ?? false) arm();
    });
    work.then(
      (value) {
        if (!done.isCompleted) done.complete(value);
      },
      onError: (Object error, StackTrace stack) {
        if (!done.isCompleted) done.completeError(error, stack);
      },
    );
    return done.future.whenComplete(() {
      deadline?.cancel();
      watch?.cancel();
    });
  }

  /// 把一个子进程（ssh 或本地 agent）当作传输。
  ///
  /// 用 [ChannelLink] 而不是直接对接行：握手、心跳、断线续传都在通道层，
  /// 少了它重连就无从谈起。
  static AgentClient _clientFor(
    Process process, {
    AskpassRun? askpass,
    Stream<List<int>>? input,
  }) => AgentClient(
    ChannelLink(
      input: input ?? process.stdout.cast<List<int>>(),
      write: (bytes) {
        try {
          process.stdin.add(bytes);
        } on Object {
          // 管道已关。
        }
      },
      close: () => process.kill(),
      // 登录期间 ssh 不产生协议字节，别让通道把它当成静默断线。
      patient: askpass == null
          ? null
          : () => askpass.busy(const Duration(seconds: 30)),
    ),
  );

  static SshPrompter? _prompterFor(
    Future<String?> Function(String prompt)? onPrompt,
  ) => onPrompt == null ? null : (prompt) => onPrompt(prompt.text);

  /// 起一条 ssh，跑一个**已经拼好的远端命令**。
  ///
  /// 命令作为**单个 argv** 交给 ssh：ssh 会把 argv 用空格拼起来再发给远端
  /// 登录 shell。自动部署的脚本本身是 `sh -c '...'`，必须作为一个整体
  /// 过去，不能拆开。
  ///
  /// `runInShell: false` 是必需的：Windows 上套一层 cmd.exe 会重新解析
  /// 脚本里的双引号，把远端命令拆坏。标准 OpenSSH 的 `ssh.exe` 在 PATH 里，
  /// 不需要 shell 才能找到。
  static Future<(Process, AskpassRun?)> _startSsh(
    String host, {
    required String command,
    required int port,
    required String? privateKeyPath,
    required AuthMethod auth,
    SshAskpass? askpass,
    SshPrompter? prompter,
  }) async {
    AskpassRun? run;
    if (askpass != null && prompter != null) {
      run = await askpass.start(prompter);
    }
    try {
      final process = await Process.start(
        'ssh',
        [
          ...sshArguments(
            destination: host,
            port: port,
            privateKeyPath: privateKeyPath,
            auth: auth,
          ),
          '--',
          command,
        ],
        runInShell: false,
        environment: run?.environment,
      );
      // 用户取消输入时，ssh 会把它当错误答案继续问；直接结束它。
      run?.onCancelled = process.kill;
      return (process, run);
    } on Object {
      await run?.close();
      rethrow;
    }
  }

  /// 拨号：起 ssh，必要时探测/上传 agent，返回之后的协议字节流。
  ///
  /// 首次连接与重连走同一条路；[resume] 决定远端桥在没有会话时是
  /// 新起守护进程（false）还是回 `FS-GONE`（true）。
  static Future<(Process, AskpassRun?, Stream<List<int>>)> _dial({
    required String host,
    required String sessionId,
    required int port,
    required String? privateKeyPath,
    required AuthMethod auth,
    required SshAskpass? askpass,
    required SshPrompter? prompter,
    required AgentBinaries? binaries,
    required String? agentOverride,
    required Duration grace,
    required bool resume,
    required StringBuffer stderr,
    ConnectCancelToken? cancel,
    String? cleanupSessionId,
  }) async {
    final deploy = binaries != null && agentOverride == null;
    final bootstrap = deploy
        ? AgentBootstrap(binaries: binaries, grace: grace)
        : null;
    final command = bootstrap == null
        ? AgentBootstrap.directCommand(
            agentPath: agentOverride ?? 'fs-agent',
            sessionId: sessionId,
            resume: resume,
            grace: grace,
          )
        : bootstrap.command(
            sessionId: sessionId,
            resume: resume,
            cleanupId: resume ? null : cleanupSessionId,
          );

    final (process, run) = await _startSsh(
      host,
      command: command,
      port: port,
      privateKeyPath: privateKeyPath,
      auth: auth,
      askpass: askpass,
      prompter: prompter,
    );
    // 从进程一起来就收 stderr：自动部署阶段失败时也要能给出原因。
    process.stderr.transform(utf8.decoder).listen(stderr.write);
    // 用户点了“取消”：立刻结束 ssh，正在跑的探测/上传也会随之失败。
    unawaited(
      cancel?.cancelled.then((_) {
        process.kill();
        unawaited(run?.close());
      }),
    );

    if (bootstrap == null) {
      return (process, run, process.stdout.cast<List<int>>());
    }
    try {
      final result = await bootstrap.run(
        io: BootstrapIo(
          input: process.stdout.cast<List<int>>(),
          write: process.stdin.add,
          flush: process.stdin.flush,
        ),
        sessionId: sessionId,
        resume: resume,
        timeout: const Duration(minutes: 10),
      );
      return (process, run, result.input);
    } on Object {
      process.kill();
      await run?.close();
      rethrow;
    }
  }

  /// 握手；[first] 为 false 表示重连，不再抛错而是安排重试。
  Future<void> _handshake({
    required bool first,
    ConnectCancelToken? cancel,
  }) async {
    try {
      await _withConnectTimeout(client.connect(), cancel: cancel);
      _attempt = 0;
      reconnecting = false;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      error = null;
      _changes.add(null);
    } on Object catch (failure) {
      final run = _askpassRun;
      error = _friendlyError(
        failure,
        _stderr.toString(),
        cancelled: run?.cancelled ?? false,
      );
      if (first) {
        unawaited(client.close());
        _process.kill();
        unawaited(run?.close());
        rethrow;
      }
      unawaited(run?.close());
      if (client.closed) {
        _remoteSessionEnded();
        return;
      }
      _scheduleReconnect();
      return;
    }

    // 连接断了：安排重连。**终端标签保留**——协议层会补齐断线期间的消息，
    // 远端的进程也还在。
    final process = _process;
    final run = _askpassRun;
    process.exitCode.then((_) {
      unawaited(run?.close());
      if (identical(run, _askpassRun)) _askpassRun = null;
      if (_disposed || _sessionEnded) return;
      _scheduleReconnect();
    });
  }

  /// 远端已经没有这个会话了：停止重拨，让界面提示重新连接。
  ///
  /// 同一个 id 接不回来——守护进程按宽限期退出后 socket 也没了，再拨只会
  /// 新起一个同 id 的守护进程，新旧通道计数对不上。重新连接会开新会话。
  void _remoteSessionEnded() {
    if (_disposed || _sessionEnded) return;
    _sessionEnded = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    reconnecting = false;
    error = '远端会话已结束，请重新连接';
    if (!_changes.isClosed) _changes.add(null);
  }

  /// 退避重连：1、2、4、8 秒，最长 10 秒，一直重试。
  void _scheduleReconnect() {
    if (_disposed || _sessionEnded || _dialing || _reconnectTimer != null) {
      return;
    }
    // 已经接上了：可能是旧进程迟到的 exitCode 回调，别再拨一次把健康
    // 连接换掉。
    if (client.linked) return;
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
    if (_disposed || _sessionEnded || _dialing) return;
    if (client.closed) {
      // 通道已经永久结束（FS-GONE / mismatch / overflow）：同一个 id
      // 接不回来，重拨只会新起一个同 id 的守护进程。
      _remoteSessionEnded();
      return;
    }
    _dialing = true;
    try {
      // 旧连接的问答目录可以收了。
      final previous = _askpassRun;
      _askpassRun = null;
      unawaited(previous?.close());

      _stderr.clear();
      final (process, run, input) = await _dial(
        host: host,
        sessionId: sessionId,
        port: _port,
        privateKeyPath: _privateKeyPath,
        auth: _auth,
        askpass: _askpass,
        prompter: _prompterFor(_onPrompt),
        binaries: _binaries,
        agentOverride: _agentOverride,
        grace: _grace,
        resume: true,
        stderr: _stderr,
      );
      _process = process;
      _askpassRun = run;

      // 拨号期间应用可能已经关了：这时 client 已关闭，不能再 attach。
      if (_disposed) {
        process.kill();
        await run?.close();
        return;
      }

      // 把新进程的字节接到**同一条**通道上。重连也可能要密码（没缓存到
      // ssh-agent，或指纹变了），所以同样带 patient。
      await _withConnectTimeout(
        client.reattach(
          ChannelLink(
            input: input,
            write: (bytes) {
              try {
                process.stdin.add(bytes);
              } on Object {
                // 管道已关。
              }
            },
            close: () => process.kill(),
            patient: run == null
                ? null
                : () => run.busy(const Duration(seconds: 30)),
          ),
        ),
      );

      if (_disposed) return;
      if (client.closed) {
        // 桥回了 FS-GONE：守护进程已经不在了。别再新建同 id 的会话。
        _remoteSessionEnded();
        return;
      }
      reconnecting = false;
      error = null;
      _attempt = 0;
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _changes.add(null);
      process.exitCode.then((_) {
        unawaited(run?.close());
        if (identical(run, _askpassRun)) _askpassRun = null;
        if (!_disposed && !_sessionEnded) _scheduleReconnect();
      });
    } on Object catch (failure) {
      final run = _askpassRun;
      unawaited(run?.close());
      if (identical(run, _askpassRun)) _askpassRun = null;
      _process.kill();
      // 认证失败：缓存的答案可能已经不对了，下一次重连要重新问，
      // 否则会拿着错误密码无限重试。
      if (_looksLikeAuthFailure(_stderr.toString())) _askpass?.forget();
      if (client.closed) {
        // 链路握手前通道就结束了：会话没了（FS-GONE / mismatch）。
        _remoteSessionEnded();
        return;
      }
      error =
          '重连失败（第 $_attempt 次）：'
          '${_friendlyError(failure, _stderr.toString(), cancelled: run?.cancelled ?? false)}';
      if (!_changes.isClosed) _changes.add(null);
      // 等 finally 把 _dialing 放下再排下一次；直接调会被 _dialing 挡住。
      scheduleMicrotask(_scheduleReconnect);
    } finally {
      _dialing = false;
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
    // 断线期间 kill 请求会一直排在可续传通道里，等下去会卡住界面。
    await terminal.close().timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    _changes.add(null);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    debugLog?.call(
      'dispose start id=$sessionId linked=${client.linked} '
      'closed=${client.closed} ended=$_sessionEnded',
    );
    _reconnectTimer?.cancel();
    // 不等每个标签的 kill：断线时那些请求会一直挂在通道里。会话结束后
    // 守护进程会收掉所有 PTY，本地只需要取消订阅。
    for (final terminal in [...terminals]) {
      unawaited(terminal.close());
    }
    terminals.clear();
    // 正常关闭要告诉远端：否则守护进程会按宽限期再挂 3 小时。
    // 网络断开时不会走到这里，那正是要保留会话的场景。
    final ended = await client.endSession();
    debugLog?.call('session.end ack=$ended');
    await client.close();
    _process.kill();
    // 等它真的退出：Windows 上进程还在时文件被锁着，调用方（比如测试
    // 的临时目录、本地 agent 的解压目录）没法清理。
    try {
      await _process.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () => -1,
      );
    } on Object {
      // 已经没了。
    }
    await _askpassRun?.close();
    _askpassRun = null;
    await _askpass?.dispose();
    if (!_changes.isClosed) await _changes.close();
    debugLog?.call('dispose done id=$sessionId');
  }

  /// 连接用的 ssh 参数。
  ///
  /// `-T`：不要终端（二进制安全）。`-e none`：关掉转义处理。保活参数
  /// 让死连接大约 45 秒内被发现。`accept-new` 第一次连接自动记指纹，
  /// 但指纹变了仍然拒绝（这是有意的：变了就该让人看一眼）。
  ///
  /// [auth] 决定只走哪一种认证：
  /// - [AuthMethod.sshConfig]：不额外限制，交给 `~/.ssh/config` 和 ssh-agent；
  /// - [AuthMethod.password]：只用密码 / keyboard-interactive，禁用公钥——
  ///   否则有可用密钥时会悄悄用密钥登录，用户选的「密码」就名不副实；
  /// - [AuthMethod.privateKey]：只走公钥，并 `IdentitiesOnly=yes`，避免
  ///   ssh-agent 里别的密钥抢先。
  static List<String> sshArguments({
    required String destination,
    int port = 22,
    String? privateKeyPath,
    AuthMethod auth = AuthMethod.sshConfig,
  }) {
    final arguments = <String>[
      '-T',
      '-e',
      'none',
      '-o',
      'BatchMode=no',
      // 被防火墙丢包时，不给 TCP 连接无限等下去。
      '-o',
      'ConnectTimeout=15',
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
    switch (auth) {
      case AuthMethod.sshConfig:
        if (privateKeyPath != null && privateKeyPath.isNotEmpty) {
          arguments.addAll(['-i', privateKeyPath]);
        }
      case AuthMethod.password:
        arguments.addAll([
          '-o',
          'PreferredAuthentications=password,keyboard-interactive',
          '-o',
          'PubkeyAuthentication=no',
        ]);
      case AuthMethod.privateKey:
        arguments.addAll(['-o', 'PreferredAuthentications=publickey']);
        if (privateKeyPath != null && privateKeyPath.isNotEmpty) {
          arguments.addAll(['-i', privateKeyPath, '-o', 'IdentitiesOnly=yes']);
        }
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

  static String _friendlyError(
    Object error,
    String stderr, {
    bool cancelled = false,
  }) {
    if (cancelled) return '已取消密码输入。';
    final text = stderr.trim();
    if (error is TimeoutException) {
      return '连接超时。${text.isEmpty ? '' : '\n$text'}';
    }
    return text.isEmpty ? '$error' : text;
  }

  /// ssh 的 stderr 看起来是认证被拒。
  ///
  /// 用来丢掉缓存的密码：否则一次输错之后，重连会一直拿错误答案重试，
  /// 用户永远等不到重新输入的机会。
  static bool _looksLikeAuthFailure(String stderr) {
    final text = stderr.toLowerCase();
    return text.contains('permission denied') ||
        text.contains('authentication failed') ||
        text.contains('too many authentication failures');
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
