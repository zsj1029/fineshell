/// agent 的方法实现。
///
/// 这一层只依赖协议与 PTY，不碰 ssh、不碰界面：传输怎么来（stdin/stdout
/// 还是别的）由 `bin/agent.dart` 决定，方便单独测试。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';

import 'files.dart';
import 'history.dart';
import 'metrics.dart';
import 'network.dart';
import 'processes.dart';
import 'pty.dart';
import 'pty_session.dart';
import 'transfer.dart';

/// 一次 agent 会话的全部状态。
class AgentSession {
  AgentSession({
    required this.peer,
    this.protocolVersion = 1,
    this.agentVersion = '0.4.5',
    this.maxExecOutputBytes = 8 << 20,
    this.isLinked,
  }) {
    streams = Streams(peer);
    _register();
  }

  final RpcPeer peer;
  final int protocolVersion;
  final String agentVersion;

  /// 传输现在通不通；守护进程模式下由 socket 那条通道回答，一次性会话
  /// 没有这个概念（进程活着就是通着）。
  ///
  /// 指标、大文件读这些「持续产生数据」的服务靠它决定要不要继续产：
  /// 断线期间产出的都会堆进通道的未确认队列。
  final bool Function()? isLinked;

  bool get linked => isLinked?.call() ?? true;

  /// `exec` 收集输出的上限，超过就截断并标 `truncated`。
  final int maxExecOutputBytes;

  late final Streams streams;

  /// 文件操作。无状态，所有方法都是异步的。
  final FileService files = FileService();

  /// 进程表。
  final ProcessService processes = ProcessService();

  /// 网络页：监听端口与连接。
  final NetworkService network = NetworkService();

  /// shell 历史命令（读 `~/.bash_history` 等）。
  final HistoryService history = HistoryService();

  /// 指标采集与推送。
  late final MetricsService metrics = MetricsService(
    peer: peer,
    streams: streams,
    isLinked: () => linked,
  );

  /// 分块读写与遍历（大文件、整个目录）。
  late final TransferService transfer = TransferService(
    peer: peer,
    streams: streams,
    isLinked: () => linked,
  );

  final Map<int, PtySession> _terminals = {};
  final Map<int, Process> _execs = {};
  int _nextTerminal = 1;
  int _nextExec = 1;

  /// 有终端或命令在跑，退出时要收尾。
  bool get busy => _terminals.isNotEmpty || _execs.isNotEmpty;

  void _register() {
    peer.handlers.addAll({
      Methods.hello: _hello,
      Methods.sessionEnd: _endSession,
      Methods.exec: _exec,
      Methods.execKill: _execKill,
      Methods.ptyOpen: _ptyOpen,
      Methods.ptyWrite: _ptyWrite,
      Methods.ptyResize: _ptyResize,
      Methods.ptyKill: _ptyKill,
      Methods.ptyAck: _ptyAck,
      ...files.handlers(),
      ...transfer.handlers(),
      ...metrics.handlers(),
      ...processes.handlers(),
      ...network.handlers(),
      ...history.handlers(),
    });
  }

  // ----------------------------------------------------------- session.end

  /// 客户端主动结束会话：答复写出去之后关掉 RPC。
  ///
  /// `_runDaemon` 把 `peer.done` 接到通道的结束上，所以这会让守护进程正常
  /// 退出并删掉 socket，不用等宽限期。用户关应用、切主机时发它；网络断开
  /// 不会发，仍按宽限期保留。
  Object? _endSession(Object? params, RpcCall call) {
    Timer(const Duration(milliseconds: 20), peer.close);
    return const <String, Object?>{};
  }

  // ---------------------------------------------------------------- hello

  Object? _hello(Object? params, RpcCall call) {
    final request = HelloRequest.fromJson(params);
    const range = ProtocolRange(1, 1);
    final version = request.protocol.negotiate(range);
    if (version == null) {
      throw RpcError(
        RpcError.methodNotFound,
        '客户端 ${request.protocol} 与本端 $range 无交集',
      );
    }
    return HelloResult(
      agent: agentVersion,
      protocol: range,
      version: version,
      capabilities: const ['pty.v1', 'exec.v1', 'fs.v1'],
      host: HostInfo(
        os: Platform.operatingSystem,
        arch: _arch(),
        paths: Platform.isWindows ? 'windows' : 'posix',
      ),
      features: {
        'pty': {'supported': ptySupported, 'shells': _candidateShells()},
        'exec': {'maxOutputBytes': maxExecOutputBytes},
        // 家目录与路径风格：客户端拼远端路径必须用这个，不能用本机的
        // package:path（Windows 客户端连 Linux 主机会拼出反斜杠）。
        'files': FileService.environment(),
      },
    ).toJson();
  }

  // ----------------------------------------------------------------- exec

  Future<Object?> _exec(Object? params, RpcCall call) async {
    final map = _asMap(params, 'exec');
    final command = map['command'];
    if (command is! String || command.isEmpty) {
      throw const RpcError(RpcError.invalidParams, 'exec 需要一个非空的 command');
    }
    final cwd = map['cwd'] as String?;
    final timeoutMs = (map['timeoutMs'] as num?)?.toInt();

    if (cwd != null && !Directory(cwd).existsSync()) {
      throw RpcError(
        RpcError.invalidParams,
        '目录不存在：$cwd',
        data: {'type': 'DirectoryNotFound'},
      );
    }

    final isWindows = Platform.isWindows;
    // 命令交给系统的 shell：与用户自己在终端里敲的一样（Unix 用 sh -c，
    // Windows 用 cmd /c）。PowerShell 特有语法要靠调用方显式写出来。
    final process = await Process.start(
      isWindows ? 'cmd.exe' : '/bin/sh',
      isWindows ? ['/c', command] : ['-c', command],
      workingDirectory: cwd,
      runInShell: false,
    );
    final id = _nextExec++;
    _execs[id] = process;

    final stdoutBytes = BytesBuilder(copy: false);
    final stderrBytes = BytesBuilder(copy: false);
    var truncated = false;

    void collect(BytesBuilder into, List<int> chunk) {
      if (into.length + chunk.length > maxExecOutputBytes) {
        final room = maxExecOutputBytes - into.length;
        if (room > 0) into.add(chunk.sublist(0, room));
        truncated = true;
        return;
      }
      into.add(chunk);
    }

    final outFuture = process.stdout.forEach((chunk) {
      collect(stdoutBytes, chunk);
    });
    final errFuture = process.stderr.forEach((chunk) {
      collect(stderrBytes, chunk);
    });

    Future<int> exited = process.exitCode;
    if (timeoutMs != null && timeoutMs > 0) {
      exited = exited.timeout(
        Duration(milliseconds: timeoutMs),
        onTimeout: () {
          process.kill();
          throw RpcError(RpcError.requestCancelled, '命令在 $timeoutMs 毫秒后超时');
        },
      );
    }

    try {
      final code = await exited;
      // 进程退出后，管道里可能还有没读完的字节。
      await Future.wait([outFuture, errFuture]);
      return ExecResult(
        exitCode: code,
        stdout: utf8.decode(stdoutBytes.takeBytes(), allowMalformed: true),
        stderr: utf8.decode(stderrBytes.takeBytes(), allowMalformed: true),
        truncated: truncated,
      ).toJson();
    } finally {
      _execs.remove(id);
    }
  }

  Object? _execKill(Object? params, RpcCall call) {
    final map = _asMap(params, 'exec.kill');
    final id = (map['id'] as num?)?.toInt();
    if (id == null) {
      throw const RpcError(RpcError.invalidParams, 'exec.kill 需要 id');
    }
    _execs.remove(id)?.kill();
    return null;
  }

  // ------------------------------------------------------------------ pty

  Future<Object?> _ptyOpen(Object? params, RpcCall call) async {
    if (!ptySupported) {
      throw const RpcError(RpcError.applicationError, '本机不支持伪终端');
    }
    final map = _asMap(params, 'pty.open');
    final id = _nextTerminal++;
    final shell = map['shell'];
    final executable = (shell is String && shell.isNotEmpty)
        ? shell
        : _defaultShell();

    final environment = <String, String>{
      ...Platform.environment,
      if (map['env'] case final Map extra)
        for (final MapEntry(:key, :value) in extra.entries)
          if (value is String) key as String: value,
    };
    // 让终端里的程序知道自己是终端（VS Code 也在做同样的事）。
    environment['TERM'] ??= 'xterm-256color';
    environment['TERM_PROGRAM'] = 'finalshell';

    final PtySession session;
    try {
      session = await PtySession.open(
        id,
        PtyLaunch(
          executable: executable,
          arguments: _shellArguments(map['args']),
          workingDirectory:
              (map['cwd'] as String?) ?? _homeDirectory(environment),
          environment: environment,
          columns: (map['columns'] as num?)?.toInt() ?? 80,
          rows: (map['rows'] as num?)?.toInt() ?? 24,
        ),
        streams,
      );
    } on PtyException catch (error) {
      throw RpcError(
        RpcError.applicationError,
        '终端启动失败：${error.message}',
        data: {'type': 'PtyStartFailed'},
      );
    }
    _terminals[id] = session;
    unawaited(
      session.exitCode.then((code) {
        _terminals.remove(id);
        peer.notify('pty.exit', {'id': id, 'exitCode': code});
      }, onError: (Object _) => _terminals.remove(id)),
    );

    return PtyOpenResult(
      sessionId: id,
      streamId: session.streamId,
      pid: session.pid,
      shell: executable,
    ).toJson();
  }

  Object? _ptyWrite(Object? params, RpcCall call) {
    final map = _asMap(params, 'pty.write');
    final session = _terminal(map);
    final data = map['data'];
    if (data is! String) {
      throw const RpcError(
        RpcError.invalidParams,
        'pty.write 需要 base64 的 data',
      );
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw const RpcError(RpcError.invalidParams, 'data 不是合法的 base64');
    }
    session.writeText(utf8.decode(bytes, allowMalformed: true));
    return null;
  }

  Object? _ptyResize(Object? params, RpcCall call) {
    final map = _asMap(params, 'pty.resize');
    final session = _terminal(map);
    final columns = (map['columns'] as num?)?.toInt() ?? 80;
    final rows = (map['rows'] as num?)?.toInt() ?? 24;
    session.resize(columns, rows);
    return null;
  }

  /// 客户端确认已消费的输出字节数（流控）。
  FutureOr<Object?> _ptyAck(Object? params, RpcCall call) {
    final map = _asMap(params, 'pty.ack');
    final session = _terminal(map);
    session.ack((map['bytes'] as num?)?.toInt() ?? 0);
    return null;
  }

  FutureOr<Object?> _ptyKill(Object? params, RpcCall call) {
    final map = _asMap(params, 'pty.kill');
    final session = _terminal(map);
    session.kill((map['signal'] as num?)?.toInt() ?? 1);
    return null;
  }

  PtySession _terminal(Map<String, Object?> map) {
    final id = (map['id'] as num?)?.toInt();
    final session = id == null ? null : _terminals[id];
    if (session == null) {
      throw RpcError(
        RpcError.invalidParams,
        '没有编号为 $id 的终端',
        data: {'type': 'TerminalNotFound'},
      );
    }
    return session;
  }

  /// 全部收尾（连接断开、agent 退出时）。
  Future<void> shutdown() async {
    metrics.shutdown();
    await transfer.shutdown();
    for (final session in [..._terminals.values]) {
      session.kill(1);
    }
    for (final process in [..._execs.values]) {
      process.kill();
    }
    _terminals.clear();
    _execs.clear();
  }

  // ---------------------------------------------------------------- 工具

  static Map<String, Object?> _asMap(Object? params, String method) {
    if (params is Map) return params.cast<String, Object?>();
    throw RpcError(RpcError.invalidParams, '$method 需要对象参数');
  }

  static List<String> _shellArguments(Object? args) {
    if (args is List) return args.whereType<String>().toList();
    return const [];
  }

  static String _homeDirectory(Map<String, String> environment) {
    if (Platform.isWindows) {
      return environment['USERPROFILE'] ?? Directory.current.path;
    }
    return environment['HOME'] ?? Directory.current.path;
  }

  static String _defaultShell() {
    if (Platform.isWindows) return _pwshOrCmd();
    final shell = Platform.environment['SHELL'];
    if (shell != null && shell.isNotEmpty) return shell;
    return File('/bin/bash').existsSync() ? '/bin/bash' : '/bin/sh';
  }

  /// Windows 上优先 PowerShell 7，其次系统 PowerShell，最后 cmd。
  static String _pwshOrCmd() {
    final path = Platform.environment['PATH'] ?? '';
    for (final name in ['pwsh.exe', 'powershell.exe']) {
      for (final dir in path.split(';')) {
        if (dir.isEmpty) continue;
        final candidate = '$dir\\$name';
        if (File(candidate).existsSync()) return candidate;
      }
    }
    return Platform.environment['ComSpec'] ?? 'cmd.exe';
  }

  static List<String> _candidateShells() {
    if (Platform.isWindows) {
      return [if (File(_pwshOrCmd()).existsSync()) _pwshOrCmd(), 'cmd.exe'];
    }
    return [
      for (final shell in [
        Platform.environment['SHELL'],
        '/bin/bash',
        '/bin/zsh',
        '/bin/sh',
      ])
        if (shell != null && File(shell).existsSync()) shell,
    ].toSet().toList();
  }

  static String _arch() {
    // Abi.current() 的字符串形如 'linux_x64'；平台名由 os 单独报。
    final abi = Abi.current().toString();
    final parts = abi.split('_');
    return parts.length > 1 ? parts[1] : abi;
  }
}
