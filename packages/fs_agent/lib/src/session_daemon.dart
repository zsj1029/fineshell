/// 会话：活得比 ssh 连接久的进程。
///
/// 移植自 BaoCode 的 `server_session.dart`（MIT）。它在 ssh 断开后继续跑，
/// 监听一个 socket；每次连接只是在它的 stdin/stdout 与那个 socket 之间做
/// 搬运（bridge）。连接断了，下一次接回同一个会话——终端、正在跑的
/// 命令、写了一半的 `vim` 缓冲，都还在。
///
/// ```text
/// ssh（桥，随时会断）
///   └── agent --session <id>（bridge，每次连接一个）
///         └── socket
///               └── agent --daemon <id>（常驻，持有会话）
/// ```
///
/// Windows 没有 SIGHUP，脱离 sshd 进程树要另想办法（BaoCode 用 WMI）；
/// 这里先只做 POSIX 的 socket 版本，Windows 走原来的直连方式。
library;

import 'dart:async';

import 'dart:io';
import 'dart:math';

import 'package:fs_protocol/fs_protocol.dart';

import 'procfs.dart';

/// 一次会话。
class Session {
  Session({
    required this.id,
    required this.runDirectory,
    this.grace = defaultGrace,
    this.heartbeat = defaultHeartbeat,
  });

  /// 从命令行参数构造：`--session <id>` 或 `--daemon <id>`，
  /// 另有 `--grace <秒>`、`--heartbeat <毫秒>`、`--run <目录>`。
  static Session? fromArguments(List<String> arguments, String home) {
    String? option(String name) {
      final at = arguments.indexOf(name);
      return at >= 0 && at + 1 < arguments.length ? arguments[at + 1] : null;
    }

    final id = option('--session') ?? option('--daemon');
    if (id == null || !isValidId(id)) return null;
    final seconds = int.tryParse(option('--grace') ?? '');
    final millis = int.tryParse(option('--heartbeat') ?? '');
    return Session(
      id: id,
      runDirectory: option('--run') ?? defaultRunDirectory(home),
      grace: seconds == null ? defaultGrace : Duration(seconds: seconds),
      heartbeat: millis == null || millis < 100
          ? defaultHeartbeat
          : Duration(milliseconds: millis),
    );
  }

  /// 连接断了之后，会话最多等多久。
  ///
  /// 太短：网络抖动一下会话就没了。太长：用户关了客户端，远端还挂着进程
  /// 和内存。3 小时是 BaoCode 的选择，实测够用。
  static const defaultGrace = Duration(hours: 3);

  /// 多久确认一次（兼心跳）。
  static const defaultHeartbeat = Duration(seconds: 5);

  /// 第一次连接最多等多久（客户端启动失败时，别让守护进程永远留着）。
  static const firstWait = Duration(minutes: 2);

  /// [runBridge] 找不到可接回的会话时的退出码。
  static const goneExitCode = 3;

  final String id;
  final String runDirectory;
  final Duration grace;
  final Duration heartbeat;

  /// 本平台能不能用「守护进程 + socket」这条路。
  ///
  /// Windows 上脱离 sshd 的进程树需要 WMI（BaoCode 的做法），这里还没做，
  /// 所以 Windows 退回「连接本身就是会话」的模式：能用，但断线即丢。
  static bool get supported => !Platform.isWindows;

  /// 哪些信号表示连接没了。
  static List<ProcessSignal> get hangups => Platform.isWindows
      ? const []
      : const [ProcessSignal.sighup, ProcessSignal.sigterm];

  /// 十六进制，客户端生成的：不含任何会指到别的路径的字符。
  static bool isValidId(String id) => RegExp(r'^[0-9a-f]{8,64}$').hasMatch(id);

  static String defaultRunDirectory(String home) => '$home/.finalshell/run';

  /// socket 可能的位置，按顺序：先 [runDirectory]，再 /tmp 下的目录。
  ///
  /// 第二个是必需的：unix socket 路径有约 108 字节的上限，用户名或家目录
  /// 一长就越界；另外有些文件系统（或挂载选项）根本不允许建 socket。
  List<String> get socketPaths => [
    if ('$runDirectory/$id'.length < 100) '$runDirectory/$id',
    '${Directory.systemTemp.path}/finalshell-${_uid()}/$id',
  ];

  /// 守护进程实际监听的 socket，监听后才有值。
  String? _bound;

  String get logPath => '${File(socketPaths.first).parent.path}/$id.log';

  static String _uid() {
    // 直接读 /proc/self/status，不调用 `id -u`。
    final uid = ProcFs().selfUid();
    if (uid != null) return '$uid';
    return Platform.environment['USER'] ?? 'user';
  }

  /// 建 socket 所在的目录，并且只有当前用户能进。
  static Future<void> _prepareFolder(String socket) async {
    final folder = File(socket).parent;
    await folder.create(recursive: true);
    // chmod(2)，不调用 chmod 命令。0700 = rwx------。
    Libc.chmod(folder.path, 0x1C0);
    final mode = (await folder.stat()).modeString();
    if (mode != 'rwx------') {
      throw FileSystemException('目录权限不是仅本人（$mode）', folder.path);
    }
  }

  static InternetAddress _address(String socket) =>
      InternetAddress(socket, type: InternetAddressType.unix);

  /// 连守护进程的 socket；没人应答返回 null。
  Future<Socket?> _connect() async {
    for (final path in socketPaths) {
      try {
        return await Socket.connect(
          _address(path),
          0,
          timeout: const Duration(seconds: 5),
        );
      } on SocketException {
        // 残留的 socket，或根本没有：试下一个位置。
      }
    }
    return null;
  }

  /// 在 stdin/stdout 与守护进程的 socket 之间搬运字节。
  ///
  /// 返回的退出码：[goneExitCode] 表示没有可接回的会话（[resume] 时）。
  Future<int> runBridge({
    required bool resume,
    required Future<int?> Function() daemon,
  }) async {
    var socket = await _connect();
    if (socket == null) {
      if (resume) {
        // 残留的 socket（守护进程被杀了）：没人应答。
        await _deleteSockets();
        stdout.writeln(ResumableChannel.goneLine);
        await stdout.flush();
        return goneExitCode;
      }
      int? pid;
      try {
        pid = await daemon();
      } on Object catch (error) {
        stderr.writeln('[fs-agent] 会话没能启动：$error');
      }
      if (pid != null) {
        final deadline = DateTime.now().add(const Duration(seconds: 20));
        while (socket == null && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          socket = await _connect();
          // 进程都没了，别再等。
          if (socket == null && !_alive(pid)) {
            socket = await _connect();
            break;
          }
        }
      }
      if (socket == null) {
        stderr.writeln('[fs-agent] 会话没能启动（见 $logPath），本次连接独立服务');
        return 1;
      }
    }

    final connected = socket;
    final ended = Completer<void>();
    void end() {
      if (!ended.isCompleted) ended.complete();
    }

    unawaited(connected.done.then((_) {}, onError: (Object _) {}));
    unawaited(stdout.done.then((_) {}, onError: (Object _) => end()));
    final input = stdin.listen(
      (data) {
        try {
          connected.add(data);
        } on Object {
          end();
        }
      },
      onDone: end,
      onError: (Object _) => end(),
    );
    final output = connected.listen(
      (data) {
        try {
          stdout.add(data);
        } on Object {
          end();
        }
      },
      onDone: end,
      onError: (Object _) => end(),
    );
    final signals = [
      for (final signal in hangups) signal.watch().listen((_) => end()),
    ];

    await ended.future;
    for (final signal in signals) {
      await signal.cancel();
    }
    await input.cancel();
    await output.cancel();
    connected.destroy();
    await stdout
        .flush()
        .timeout(const Duration(seconds: 2), onTimeout: () {})
        .catchError((Object _) {});
    return 0;
  }

  static bool _alive(int pid) {
    try {
      // kill(pid, 0)，不调用 kill 命令。
      return Libc.exists(pid);
    } on Object {
      return true;
    }
  }

  /// 把自己作为守护进程启动，脱离 ssh 会话（收不到它的 SIGHUP）。
  Future<int> startDaemon(List<String> arguments) async {
    final script = Platform.script.toFilePath();
    final jit =
        script.endsWith('.dart') ||
        script.endsWith('.dill') ||
        script.endsWith('.snapshot');
    final process = await Process.start(Platform.resolvedExecutable, [
      if (jit) ...[...Platform.executableArguments, script],
      '--daemon',
      id,
      '--run',
      runDirectory,
      '--grace',
      '${grace.inSeconds}',
      '--heartbeat',
      '${heartbeat.inMilliseconds}',
      ...arguments,
    ], mode: ProcessStartMode.detached);
    return process.pid;
  }

  /// 在 socket 上服务这个会话。
  ///
  /// [serve] 用 peer 答复请求；连接来来去去，会话一直在。直到 [grace]
  /// 内没有连接、或通道结束。
  Future<bool> runDaemon({
    required RpcPeer Function(
      Stream<String> lines,
      void Function(String) send,
      bool Function() linked,
    )
    serve,
    void Function(String message)? log,
  }) async {
    final say = log ?? (_) {};
    final ServerSocket listener;
    try {
      listener = await _bind();
    } on _AlreadyServed {
      return true;
    }

    final channel = ResumableChannel(heartbeat: heartbeat);
    final peer = serve(channel.messages, channel.send, () => channel.linked);

    Socket? current;
    Timer? waiting;
    var ever = false;

    void wait() {
      waiting?.cancel();
      final limit = ever || grace < firstWait ? grace : firstWait;
      waiting = Timer(limit, () {
        say('${limit.inSeconds} 秒没有连接：结束会话');
        channel.close();
      });
    }

    wait();
    channel.linkChanges.listen((up) {
      say(up ? '已连接' : '连接断开');
      if (up) {
        ever = true;
        waiting?.cancel();
      } else {
        wait();
      }
    });

    void attach(Socket socket, Stream<List<int>> input) {
      current?.destroy();
      current = socket;
      unawaited(
        channel.attach(
          ChannelLink(input: input, write: socket.add, close: socket.destroy),
        ),
      );
    }

    listener.listen((socket) {
      unawaited(socket.done.then((_) {}, onError: (Object _) {}));
      attach(socket, socket);
    });

    final end = await Future.any<ChannelEnd>([
      peer.done.then((_) => ChannelEnd.closed),
      channel.ended,
    ]);
    say('会话结束（${end.name}）');
    waiting?.cancel();
    await current
        ?.flush()
        .timeout(const Duration(seconds: 2), onTimeout: () {})
        .catchError((Object _) {});
    channel.close();
    current?.destroy();
    await listener.close();
    await _deleteSocket(_bound);
    return end == ChannelEnd.closed;
  }

  static Future<void> _deleteSocket(String? path) async {
    if (path == null) return;
    try {
      await File(path).delete();
    } on FileSystemException {
      // 已经没了。
    }
  }

  Future<void> _deleteSockets() async {
    for (final path in socketPaths) {
      await _deleteSocket(path);
    }
  }

  /// 在 [socketPaths] 里第一个能监听的位置监听。
  Future<ServerSocket> _bind() async {
    // 已经有同一个会话的守护进程在跑。
    final other = await _connect();
    if (other != null) {
      other.destroy();
      throw const _AlreadyServed();
    }
    Object? failed;
    for (final path in socketPaths) {
      try {
        await _prepareFolder(path);
        // 残留的、没人应答的 socket。
        await _deleteSocket(path);
        final listener = await ServerSocket.bind(_address(path), 0);
        _bound = path;
        return listener;
      } on Exception catch (error) {
        failed = error;
      }
    }
    throw failed!;
  }

  /// 生成一个会话 id。
  static String newId() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }
}

class _AlreadyServed implements Exception {
  const _AlreadyServed();
}
