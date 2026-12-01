/// 客户端：在协议之上提供「连上、开终端、敲字、跑命令、读写文件」。
///
/// 不做 Flutter：终端渲染、标签页、界面都在上层。这里只保证行为可测——
/// 用内存管道就能跑完整流程，不需要真的 ssh。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';

export 'src/bootstrap.dart';

/// 连上之后的一条远程终端。
class TerminalSession {
  TerminalSession._({
    required this.id,
    required this.streamId,
    required this.pid,
    required this.shell,
    required Stream<Uint8List> output,
    required this.exitCode,
    required RpcPeer peer,
  }) : output = output,
       _peer = peer;

  /// 会话编号，`pty.*` 方法用它。
  final int id;

  /// 输出流的编号。
  final int streamId;

  final int pid;
  final String shell;

  /// 终端输出，进程退出时关闭。
  final Stream<Uint8List> output;

  /// 退出码。连接断开时以 -1 完成，**不抛错**——调用方常常不 await 它，
  /// 抛错的 Future 没人接就是未捕获异常，会把进程带崩。
  final Future<int> exitCode;

  final RpcPeer _peer;

  /// 敲一段文本（按 UTF-8 编码）。
  Future<void> write(String text) =>
      writeBytes(Uint8List.fromList(utf8.encode(text)));

  /// 敲原始字节（控制序列、粘贴的内容）。
  Future<void> writeBytes(Uint8List bytes) async {
    await _peer.request(Methods.ptyWrite, {
      'id': id,
      'data': base64Encode(bytes),
    });
  }

  Future<void> resize(int columns, int rows) => _peer.request(
    Methods.ptyResize,
    {'id': id, 'columns': columns, 'rows': rows},
  );

  /// 发信号，默认挂断（关标签时的行为）。
  Future<void> kill([int signal = 1]) =>
      _peer.request(Methods.ptyKill, {'id': id, 'signal': signal});

  /// 告诉服务端「这段输出我已经消费掉了」。
  ///
  /// 流控靠它：服务端未确认的输出超过水位就暂停读 PTY，进程随之阻塞。
  /// **消费完必须调**，否则输出量大时服务端会一直停着，终端看起来卡死。
  void ack(int bytes) {
    if (bytes <= 0) return;
    // 失败必须静默：老 agent 不认识 pty.ack（新功能），连接也可能已经
    // 断了。抛出去的 Future 没人接就是未捕获异常，会把进程带崩。
    _peer.request(Methods.ptyAck, {'id': id, 'bytes': bytes}).ignore();
  }

  /// 重连之后重建：编号不变（远端会话还活着），只换输出与 peer。
  factory TerminalSession.rebound({
    required int id,
    required int streamId,
    required int pid,
    required String shell,
    required Stream<Uint8List> output,
    required RpcPeer peer,
  }) => TerminalSession._(
    id: id,
    streamId: streamId,
    pid: pid,
    shell: shell,
    output: output,
    // 重连后的退出码由新的流结束来定；这个 Future 只用于「进程退出」。
    exitCode: Completer<int>().future,
    peer: peer,
  );
}

/// 一次连接。
///
/// 内部是一条 [ResumableChannel]：连接断了又接回来，未完成的请求不会丢。
/// 一次性模式（不走守护进程）下也要用它——握手、心跳、去重都在那一层，
/// 少了它就只能是「裸 JSON-RPC」，断线即失效。
class AgentClient {
  AgentClient(ChannelLink link, {Duration? silence})
    : _channel = ResumableChannel(
        silence: silence ?? const Duration(seconds: 30),
      ) {
    _peer = RpcPeer(_channel.messages, _channel.send);
    unawaited(_channel.attach(link));
    _streams = Streams(_peer);
    // 断线时让调用方拿到明确的结果，而不是永远等一个请求。
    // 两种「结束」都要收尾：
    //   - 通道永久结束（对端没有这个会话了、或主动关闭）；
    //   - RPC 层结束（行流断了）。
    // 只看 peer.done 不够：通道先结束、peer 还在等的时候，退出码就永远
    // 挂着，终端标签会一直显示「运行中」。
    unawaited(_peer.done.then((_) => _onClosed()));
    unawaited(_channel.ended.then((_) => _onClosed()));
  }

  final ResumableChannel _channel;

  late final RpcPeer _peer;
  late final Streams _streams;

  /// 底层通道，重连时用。
  ResumableChannel get channel => _channel;

  /// 通道永久结束时完成，带回原因（主动关闭、会话没了、计数不一致…）。
  Future<ChannelEnd> get ended => _channel.ended;

  /// 传输现在是否连着（断线重连期间为 false）。
  bool get linked => _channel.linked;

  /// 把新的传输接上去（重连），等它完成握手再返回。
  Future<void> reattach(ChannelLink link) => _channel.attachAndWait(link);

  /// 告诉远端「这个会话不要了」。
  ///
  /// 用在应用关闭、切换主机时：守护进程立刻退出（连同 PTY 子进程），
  /// 不必等宽限期。网络断开时**不要**调它——那正是要保留会话的场景。
  ///
  /// 老 agent 不认识这个方法，会回 `unsupported`；连接也可能已经断了。
  /// 返回是否拿到了对端的答复（诊断与清理兜底用）。
  Future<bool> endSession() async {
    if (closed) return false;
    try {
      await _peer
          .request(Methods.sessionEnd)
          .timeout(const Duration(seconds: 2));
      return true;
    } on Object {
      return false;
    }
  }

  /// 待开启的终端：编号 → 等退出码的地方。
  final Map<int, Completer<int>> _exits = {};

  /// 在 openTerminal 登记之前就到达的 pty.exit（命令立刻就结束了）。
  final Map<int, int> _earlyExitCodes = {};

  final StreamController<(String, Object?)> _events =
      StreamController.broadcast();

  /// 握手结果；连上之前为 null。
  HelloResult? hello;

  /// agent 推来的事件（`pty.exit` 等）。
  Stream<(String, Object?)> get events => _events.stream;

  bool get closed => _channel.isClosed;

  /// 底层 RPC，给需要自己发消息的调用方。
  RpcPeer get peer => _peer;

  /// 接回一个已经握手过的会话（重连时用）。
  ///
  /// **不要**在重连后调 [connect]：远端会话是有状态的，`hello` 只在
  /// 会话建立时用一次。重连只是把管道重新接上，通道层会补齐断线期间
  /// 的消息。
  ///
  /// [hello] 传上一次握手的结果，之后 [paths]、[home] 才有值。
  void resume(HelloResult previous) {
    _peer.notificationHandlers['pty.exit'] = _onPtyExit;
    hello = previous;
  }

  /// 握手。失败（含版本无交集）时抛异常。
  Future<HelloResult> connect({
    String clientVersion = '0.1.0',
    ProtocolRange protocol = const ProtocolRange(1, 1),
    List<String> capabilities = const ['pty.v1', 'exec.v1', 'fs.v1'],
  }) async {
    _peer.notificationHandlers['pty.exit'] = _onPtyExit;
    final request = HelloRequest(
      client: 'finalshell/$clientVersion',
      protocol: protocol,
      capabilities: capabilities,
    );
    final raw = await _peer.request(Methods.hello, request.toJson());
    final result = negotiate(request, (raw as Map).cast<String, Object?>());
    hello = result;
    return result;
  }

  /// 开一个终端。
  Future<TerminalSession> openTerminal({
    String? shell,
    List<String> args = const [],
    String? workingDirectory,
    Map<String, String> env = const {},
    int columns = 80,
    int rows = 24,
  }) async {
    final raw = await _peer.request(Methods.ptyOpen, {
      if (shell != null) 'shell': shell,
      if (args.isNotEmpty) 'args': args,
      if (workingDirectory != null) 'cwd': workingDirectory,
      if (env.isNotEmpty) 'env': env,
      'columns': columns,
      'rows': rows,
    });
    final result = PtyOpenResult.fromJson(raw);

    // pty.exit 可能在 pty.open 的答复之前就到（命令立刻就结束了）。
    final exit = Completer<int>();
    _exits[result.sessionId] = exit;
    final early = _earlyExitCodes.remove(result.sessionId);
    if (early != null) exit.complete(early);

    // agent 已经开始往这条流写字节了，先登记，免得第一批输出丢掉。
    final incoming = _streams.register(result.streamId, kind: 'pty');
    unawaited(
      incoming.done.then((_) {
        final pending = _exits.remove(result.sessionId);
        if (pending != null && !pending.isCompleted) pending.complete(-1);
      }),
    );

    // 输出流外面包一层自动确认：调用方只管消费，不用记着发 ack。
    // 合并成小批再发（每次 64 KiB 或流结束），避免每块一次往返。
    final acked = StreamController<Uint8List>();
    var pendingAck = 0;
    void flushAck() {
      if (pendingAck == 0) return;
      final bytes = pendingAck;
      pendingAck = 0;
      _peer.request(Methods.ptyAck, {
        'id': result.sessionId,
        'bytes': bytes,
      }).ignore();
    }

    // **必须定时确认**，不能只靠「攒够 64 KiB」：
    // 服务端暂停读 PTY 之后，客户端不再收到数据，也就不会再攒够——
    // 双方互等，死锁。定时器保证即使没有新数据，未确认量也会被清掉。
    // 这就是实测里「卡在 436 KB 再也不动」的原因。
    final ackTimer = Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => flushAck(),
    );

    incoming.bytes.listen(
      (chunk) {
        if (!acked.isClosed) acked.add(chunk);
        pendingAck += chunk.length;
        if (pendingAck >= 16 * 1024) flushAck();
      },
      onDone: () {
        ackTimer.cancel();
        flushAck();
        if (!acked.isClosed) unawaited(acked.close());
      },
      onError: (Object error) {
        ackTimer.cancel();
        flushAck();
        if (!acked.isClosed) {
          acked.addError(error);
          unawaited(acked.close());
        }
      },
    );

    return TerminalSession._(
      id: result.sessionId,
      streamId: result.streamId,
      pid: result.pid,
      shell: result.shell,
      output: acked.stream,
      exitCode: exit.future,
      peer: _peer,
    );
  }

  /// 跑一条命令，收集输出。
  Future<ExecResult> exec(
    String command, {
    String? workingDirectory,
    Duration? timeout,
  }) async {
    final raw = await _peer.request(Methods.exec, {
      'command': command,
      if (workingDirectory != null) 'cwd': workingDirectory,
      if (timeout != null) 'timeoutMs': timeout.inMilliseconds,
    });
    return ExecResult.fromJson(raw);
  }

  // ------------------------------------------------------------ 文件

  /// 远端路径规则。握手前是 posix，握手后按 agent 报的来。
  RemotePath get paths {
    final style = hello?.host.paths ?? 'posix';
    return RemotePath(style);
  }

  /// 远端家目录；握手前为 null。
  String? get home {
    final files = hello?.features['files'];
    return files is Map ? files['home'] as String? : null;
  }

  /// 列目录。
  Future<List<FileEntry>> list(String path) async {
    final raw = await _peer.request(Methods.fsList, {'path': path});
    final map = (raw as Map).cast<String, Object?>();
    return [
      for (final entry in (map['entries'] as List).cast<Map>())
        FileEntry.fromJson(entry.cast<String, Object?>()),
    ];
  }

  /// 取一项的元信息。
  Future<FileEntry> stat(String path) async {
    final raw = await _peer.request(Methods.fsStat, {'path': path});
    return FileEntry.fromJson((raw as Map).cast<String, Object?>());
  }

  /// 读文件。
  Future<Uint8List> read(String path) async {
    final raw = await _peer.request(Methods.fsRead, {'path': path});
    final map = (raw as Map).cast<String, Object?>();
    return base64Decode(map['data']! as String);
  }

  /// 写文件（父目录自动创建，原子替换）。
  Future<void> write(String path, Uint8List bytes) async {
    await _peer.request(Methods.fsWrite, {
      'path': path,
      'data': base64Encode(bytes),
    });
  }

  Future<void> makeDirectory(String path) =>
      _peer.request(Methods.fsMkdir, {'path': path});

  Future<void> rename(String from, String to) =>
      _peer.request(Methods.fsRename, {'from': from, 'to': to});

  Future<void> delete(String path, {bool recursive = false}) =>
      _peer.request(Methods.fsDelete, {'path': path, 'recursive': recursive});

  // ---- 分块传输（大文件）----

  /// 读一个大文件：边收边回调，不必整个放进内存。
  ///
  /// [onProgress] 每收到一块调一次（已收字节数、总字节数）。
  Future<Uint8List> readStream(
    String path, {
    void Function(int received, int total)? onProgress,
    int chunkSize = 512 * 1024,
  }) async {
    final raw = await _peer.request(Methods.fsReadStream, {'path': path});
    final map = (raw as Map).cast<String, Object?>();
    final streamId = (map['streamId'] as num).toInt();
    final total = (map['size'] as num?)?.toInt() ?? 0;

    final stream = _streams.register(streamId, kind: 'file');
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream.bytes) {
      builder.add(chunk);
      onProgress?.call(builder.length, total);
    }
    return builder.takeBytes();
  }

  /// 把 [source] 分段读出并上传到 [path]。
  ///
  /// [source] 可以从文件流读，也可以从内存给；[onProgress] 做进度显示。
  /// 传完后远端才把临时文件改名就位，中途失败不会留下半个文件。
  Future<void> upload(
    String path,
    Stream<List<int>> source, {
    int? size,
    void Function(int sent, int? total)? onProgress,
    int chunkSize = 512 * 1024,
  }) async {
    final raw = await _peer.request(Methods.fsWriteStream, {
      'path': path,
      if (size != null) 'size': size,
    });
    final streamId = ((raw as Map)['streamId'] as num).toInt();

    var sent = 0;
    final pending = BytesBuilder(copy: false);
    try {
      await for (final chunk in source) {
        pending.add(chunk);
        // 攒够一块再发：每块一次 RPC，太小会让往返开销占主导。
        while (pending.length >= chunkSize) {
          final bytes = pending.takeBytes();
          final head = Uint8List.sublistView(bytes, 0, chunkSize);
          final rest = Uint8List.sublistView(bytes, chunkSize);
          await _peer.request(Methods.fsWriteChunk, {
            'streamId': streamId,
            'data': base64Encode(head),
          });
          sent += head.length;
          onProgress?.call(sent, size);
          if (rest.isNotEmpty) pending.add(rest);
        }
      }
      if (pending.length > 0) {
        final bytes = pending.takeBytes();
        await _peer.request(Methods.fsWriteChunk, {
          'streamId': streamId,
          'data': base64Encode(bytes),
        });
        sent += bytes.length;
        onProgress?.call(sent, size);
      }
      await _peer.request(Methods.fsCloseStream, {'streamId': streamId});
    } on Object {
      // 失败就**放弃**这条写流：远端删掉临时文件。不能走 closeStream，
      // 那会把半个文件改名就位——看起来传成功了，内容是坏的。
      try {
        await _peer.request(Methods.fsAbortStream, {'streamId': streamId});
      } on Object {
        // 连接也可能已经断了。
      }
      rethrow;
    }
  }

  /// 递归遍历，边收边回调。
  Future<void> walk(String path, void Function(FileEntry entry) onEntry) async {
    final raw = await _peer.request(Methods.fsWalk, {'path': path});
    final streamId = ((raw as Map)['streamId'] as num).toInt();
    final stream = _streams.register(streamId, kind: 'walk');

    // 用码点而不是 '\n' 字面量：这段代码由脚本生成，转义容易在传递中
    // 被还原成真的换行，把字符串截断。
    final newline = String.fromCharCode(10);
    var pending = '';
    await for (final chunk in stream.bytes) {
      pending += utf8.decode(chunk, allowMalformed: true);
      var index = pending.indexOf(newline);
      while (index >= 0) {
        final line = pending.substring(0, index);
        pending = pending.substring(index + 1);
        if (line.trim().isNotEmpty) {
          onEntry(
            FileEntry.fromJson(
              (jsonDecode(line) as Map).cast<String, Object?>(),
            ),
          );
        }
        index = pending.indexOf(newline);
      }
    }
  }

  // ---- 监控 ----

  /// 列出采集器与它们在本机的可用性。
  Future<List<CollectorInfo>> collectors() async {
    final raw = await _peer.request(Methods.metricsCollectors);
    final list = ((raw as Map)['collectors'] as List).cast<Map>();
    return [
      for (final entry in list)
        CollectorInfo.fromJson(entry.cast<String, Object?>()),
    ];
  }

  /// 订阅指标：每轮结果从返回的 [MetricSubscription.rows] 出来。
  Future<MetricSubscription> subscribeMetrics({
    List<String>? names,
    int? intervalMs,
  }) async {
    final raw = await _peer.request(Methods.metricsSubscribe, {
      if (names != null) 'names': names,
      if (intervalMs != null) 'intervalMs': intervalMs,
    });
    final map = (raw as Map).cast<String, Object?>();
    final streamId = (map['streamId'] as num).toInt();
    final stream = _streams.register(streamId, kind: 'metrics');
    return MetricSubscription._(stream, streamId);
  }

  /// 一次性的当前值（列表页用）。
  Future<Map<String, Object?>> metricsSnapshot({List<String>? names}) async {
    final raw = await _peer.request(Methods.metricsSubscribe, {
      if (names != null) 'names': names,
      'rollup': true,
    });
    final map = (raw as Map).cast<String, Object?>();
    // 没有可用采集器时（Windows、缺权限）agent 回 `{streamId: 0, empty: true}`：
    // 返回空对象，而不是去登记一个编号为 0 的流再干等。
    if (map['empty'] == true) return const {};
    final streamId = (map['streamId'] as num).toInt();
    final stream = _streams.register(streamId, kind: 'metrics');
    final buffer = StringBuffer();
    await for (final chunk in stream.bytes) {
      buffer.write(utf8.decode(chunk, allowMalformed: true));
    }
    final text = buffer.toString().trim();
    if (text.isEmpty) return const {};
    return (jsonDecode(text.split(String.fromCharCode(10)).first) as Map)
        .cast<String, Object?>();
  }

  /// 进程表。[sort] 是 `cpu` 或 `mem`。
  Future<List<ProcessInfo>> processes({
    String sort = 'mem',
    int limit = 300,
  }) async {
    final raw = await _peer.request(Methods.processList, {
      'sort': sort,
      'limit': limit,
    });
    final list = ((raw as Map)['processes'] as List).cast<Map>();
    return [
      for (final entry in list)
        ProcessInfo.fromJson(entry.cast<String, Object?>()),
    ];
  }

  /// shell 历史命令：读远端 `~/.bash_history` 等文件。
  ///
  /// 不用 `history` 内建：它只在交互 shell 里有，而且受 HISTSIZE 截断。
  Future<HistorySnapshot> history() async {
    final raw = await _peer.request(
      Methods.historyList,
      const <String, Object?>{},
    );
    return HistorySnapshot.fromJson((raw as Map).cast<String, Object?>());
  }

  /// 网络页：监听端口与已建立的连接（数据来自远端 `ss`）。
  Future<NetSnapshot> network() async {
    final raw = await _peer.request(
      Methods.netListen,
      const <String, Object?>{},
    );
    return NetSnapshot.fromJson((raw as Map).cast<String, Object?>());
  }

  /// 单个进程的详情（命令行、工作目录、可执行文件、环境变量）。
  Future<ProcessDetail> processDetail(int pid) async {
    final raw = await _peer.request(Methods.processDetail, {'pid': pid});
    return ProcessDetail.fromJson((raw as Map).cast<String, Object?>());
  }

  /// 重连后把一条已知编号的流重新登记到本端。
  ///
  /// 远端会话还活着，所以流的编号依然有效——不重新 `register` 的话，
  /// 补发来的字节会找不到归属而被丢弃。
  IncomingStream? reserveStream(int streamId, {String kind = 'pty'}) {
    if (_streams.incoming(streamId) != null) {
      return _streams.incoming(streamId);
    }
    return _streams.register(streamId, kind: kind);
  }

  /// 断开。
  Future<void> close() async {
    _peer.close();
    _onClosed();
    if (!_events.isClosed) await _events.close();
  }

  void _onPtyExit(Object? params) {
    if (params is! Map) return;
    final id = (params['id'] as num?)?.toInt();
    final code = (params['exitCode'] as num?)?.toInt() ?? -1;
    if (id == null) return;
    final pending = _exits.remove(id);
    if (pending != null) {
      if (!pending.isCompleted) pending.complete(code);
    } else {
      _earlyExitCodes[id] = code;
    }
    if (!_events.isClosed) _events.add(('pty.exit', params));
  }

  void _onClosed() {
    // 退出码用 -1 收尾，不抛错（见 TerminalSession.exitCode 的说明）。
    for (final exit in _exits.values) {
      if (!exit.isCompleted) exit.complete(-1);
    }
    _exits.clear();
    _earlyExitCodes.clear();
    _streams.failAll(const RpcClosed());
  }
}

/// 一个采集器的信息。
class CollectorInfo {
  const CollectorInfo({
    required this.name,
    required this.interval,
    required this.needs,
    required this.available,
    this.reason,
  });

  final String name;
  final Duration interval;

  /// 需要什么权限（`user` / `root` / `group`）。
  final String needs;

  final bool available;

  /// 不可用的原因；可用时为 null。
  final String? reason;

  factory CollectorInfo.fromJson(Map<String, Object?> json) {
    final availability = json['available'];
    final available = availability is Map ? availability['ok'] == true : true;
    return CollectorInfo(
      name: json['name'] as String? ?? '',
      interval: Duration(
        milliseconds: (json['intervalMs'] as num?)?.toInt() ?? 1000,
      ),
      needs: json['needs'] as String? ?? 'user',
      available: available,
      reason: availability is Map ? availability['reason'] as String? : null,
    );
  }
}

/// 一条指标订阅：持续产出每轮的采样。
class MetricSubscription {
  MetricSubscription._(this._stream, this.id);

  final IncomingStream _stream;

  /// 流编号，取消时用。
  final int id;

  /// 每一轮的采样结果。
  Stream<Map<String, Object?>> get rows async* {
    final newline = String.fromCharCode(10);
    var pending = '';
    await for (final chunk in _stream.bytes) {
      pending += utf8.decode(chunk, allowMalformed: true);
      var index = pending.indexOf(newline);
      while (index >= 0) {
        final line = pending.substring(0, index);
        pending = pending.substring(index + 1);
        if (line.trim().isNotEmpty) {
          yield (jsonDecode(line) as Map).cast<String, Object?>();
        }
        index = pending.indexOf(newline);
      }
    }
  }

  /// 停止订阅。
  void cancel() => _stream.cancel();
}

/// 一个进程（进程表的一行）。
class ProcessInfo {
  const ProcessInfo({
    required this.pid,
    required this.user,
    required this.memory,
    required this.cpu,
    required this.command,
    required this.executable,
  });

  final int pid;
  final String user;
  final int memory;
  final double cpu;

  /// `名称|命令行`（FinalShell 的写法）。
  final String command;
  final String executable;

  factory ProcessInfo.fromJson(Map<String, Object?> json) => ProcessInfo(
    pid: (json['pid'] as num?)?.toInt() ?? 0,
    user: json['user'] as String? ?? '',
    memory: (json['memory'] as num?)?.toInt() ?? 0,
    cpu: (json['cpu'] as num?)?.toDouble() ?? 0,
    command: json['command'] as String? ?? '',
    executable: json['path'] as String? ?? '',
  );
}

/// 网络页里的一个监听端口。
class NetListener {
  const NetListener({
    required this.address,
    required this.port,
    required this.pid,
    required this.name,
    required this.connections,
    required this.remoteAddresses,
    required this.uploadRate,
    required this.downloadRate,
  });

  final String address;
  final int port;

  /// 监听它的进程；看不到（没有权限或内核态）时为 null。
  final int? pid;
  final String? name;

  /// 已建立的连接数。
  final int connections;

  /// 不同远端地址的个数。
  final int remoteAddresses;

  /// 这个监听下所有连接的**当前速率**（字节/秒），不是累计总量。
  final int uploadRate;
  final int downloadRate;

  factory NetListener.fromJson(Map<String, Object?> json) => NetListener(
    address: json['address'] as String? ?? '',
    port: (json['port'] as num?)?.toInt() ?? 0,
    pid: (json['pid'] as num?)?.toInt(),
    name: json['name'] as String?,
    connections: (json['connections'] as num?)?.toInt() ?? 0,
    remoteAddresses: (json['remoteAddresses'] as num?)?.toInt() ?? 0,
    uploadRate: (json['uploadBytesPerSecond'] as num?)?.toInt() ?? 0,
    downloadRate: (json['downloadBytesPerSecond'] as num?)?.toInt() ?? 0,
  );
}

/// 网络页里的一条已建立连接。
/// 一条连接的方向：别人连进来的，还是进程自己连出去的。
enum NetDirection {
  inbound,
  outbound;

  static NetDirection parse(Object? value) =>
      value == 'outbound' ? NetDirection.outbound : NetDirection.inbound;
}

class NetConnection {
  const NetConnection({
    required this.localAddress,
    required this.localPort,
    required this.remoteAddress,
    required this.remotePort,
    required this.pid,
    required this.name,
    required this.uploadRate,
    required this.downloadRate,
    this.direction = NetDirection.inbound,
  });

  final String localAddress;
  final int localPort;
  final String remoteAddress;
  final int remotePort;
  final int? pid;
  final String? name;

  /// 当前速率（字节/秒），不是累计总量。
  final int uploadRate;
  final int downloadRate;

  /// 入站 / 出站。
  final NetDirection direction;

  factory NetConnection.fromJson(Map<String, Object?> json) => NetConnection(
    localAddress: json['localAddress'] as String? ?? '',
    localPort: (json['localPort'] as num?)?.toInt() ?? 0,
    remoteAddress: json['remoteAddress'] as String? ?? '',
    remotePort: (json['remotePort'] as num?)?.toInt() ?? 0,
    pid: (json['pid'] as num?)?.toInt(),
    name: json['name'] as String?,
    uploadRate: (json['uploadBytesPerSecond'] as num?)?.toInt() ?? 0,
    downloadRate: (json['downloadBytesPerSecond'] as num?)?.toInt() ?? 0,
    direction: NetDirection.parse(json['direction']),
  );
}

/// `history.list` 的结果。
class HistorySnapshot {
  const HistorySnapshot({
    required this.shell,
    required this.path,
    required this.commands,
    this.unsupported,
  });

  /// 读到的是哪个 shell 的历史（`bash` / `zsh` / `fish`）。
  final String? shell;

  /// 文件路径。
  final String? path;

  /// 按时间正序（旧的在前）。
  final List<String> commands;

  /// 非空表示远端没有历史文件，或平台不支持（如 Windows）。
  final String? unsupported;

  factory HistorySnapshot.fromJson(Map<String, Object?> json) =>
      HistorySnapshot(
        shell: json['shell'] as String?,
        path: json['path'] as String?,
        commands: [
          for (final command in (json['commands'] as List? ?? const [])
              .whereType<String>())
            command,
        ],
        unsupported: json['unsupported'] as String?,
      );
}

/// `net.listen` 的结果。[unsupported] 非空时（如 Windows）两个列表都是空的。
class NetSnapshot {
  const NetSnapshot({
    required this.listeners,
    required this.connections,
    this.unsupported,
  });

  final List<NetListener> listeners;
  final List<NetConnection> connections;
  final String? unsupported;

  factory NetSnapshot.fromJson(Map<String, Object?> json) => NetSnapshot(
    listeners: [
      for (final entry in (json['listeners'] as List? ?? const []).cast<Map>())
        NetListener.fromJson(entry.cast<String, Object?>()),
    ],
    connections: [
      for (final entry
          in (json['connections'] as List? ?? const []).cast<Map>())
        NetConnection.fromJson(entry.cast<String, Object?>()),
    ],
    unsupported: json['unsupported'] as String?,
  );
}

/// `process.detail` 的结果。读不到的字段为 null；[environUnavailable] 表示
/// 没有权限读环境变量（别人的进程、非 root）。
class ProcessDetail {
  const ProcessDetail({
    required this.pid,
    required this.cmdline,
    required this.cwd,
    required this.exe,
    required this.environ,
    required this.environUnavailable,
  });

  final int pid;
  final String? cmdline;
  final String? cwd;
  final String? exe;

  /// `KEY=VALUE` 列表。
  final List<String>? environ;
  final bool environUnavailable;

  factory ProcessDetail.fromJson(Map<String, Object?> json) => ProcessDetail(
    pid: (json['pid'] as num?)?.toInt() ?? 0,
    cmdline: json['cmdline'] as String?,
    cwd: json['cwd'] as String?,
    exe: json['exe'] as String?,
    environ: (json['environ'] as List?)?.cast<String>(),
    environUnavailable: json['environUnavailable'] as bool? ?? false,
  );
}
