/// 流：一条连续的字节序列，用通知逐块送过去。
///
/// 移植自 BaoCode 的 `server_streams.dart`（MIT）与它的 `pty/output` 做法，
/// 但把「谁的流」这件事写清楚：**流总是由开它的一方发送**，编号随开启它
/// 的请求结果告诉对方。所以不存在编号冲突，也不需要为每块数据编方向位。
///
/// ## 为什么用 base64 通知，而不是二进制帧
///
/// 行协议（见 [ResumableChannel]）要求一条消息占一行。二进制要放进行里
/// 只能 base64。代价是 33% 体积，换来：
///
/// - 协议可用肉眼读、可手动调试；
/// - 不必在续传层里再处理「半条二进制消息」；
/// - 吞吐受 TCP 与 JSON 编码限制，而不是协议设计——实测见文档。
///
/// 终端输出通常每秒几 KB，base64 完全够用。大文件另走 `fs/*` 分块请求。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'rpc_error.dart';
import 'rpc_peer.dart';

/// 流相关的方法名。
class StreamMethods {
  const StreamMethods._();

  /// 数据块：`{stream: <id>, data: <base64>}`。
  static const data = 'stream/data';

  /// 结束：`{stream: <id>}`。
  static const done = 'stream/done';

  /// 出错：`{stream: <id>, error: {...}}`。
  static const error = 'stream/error';

  /// 请求方主动结束：`{stream: <id>}`。
  static const cancel = 'stream/cancel';
}

/// 一个二进制块；空块表示流结束。
class StreamChunk {
  const StreamChunk(this.bytes);

  final Uint8List bytes;

  bool get isEmpty => bytes.isEmpty;
}

/// 本端开的一条流：往外发数据，并负责发结束信号。
class OutgoingStream {
  OutgoingStream._(this.id, this.kind, this._peer);

  /// 本端分配的编号，随开启它的结果告诉对端。
  final int id;

  /// 用途（`pty`、`file`…），只用于日志与调试。
  final String kind;

  final RpcPeer _peer;

  int _offset = 0;
  bool _closed = false;

  final Completer<void> _done = Completer<void>();

  /// 这条流结束时完成（本端 close，或对端取消）。
  Future<void> get done => _done.future;

  /// 已经发出的字节数。
  int get offset => _offset;

  bool get closed => _closed;

  /// 发一段字节。
  void add(List<int> bytes) {
    if (_closed || bytes.isEmpty) return;
    _peer.notify(StreamMethods.data, {
      'stream': id,
      'data': base64Encode(bytes),
    });
    _offset += bytes.length;
  }

  /// 发一段文本（UTF-8）。
  void addText(String text) => add(utf8.encode(text));

  /// 结束这条流，并告诉对端。重复调用无副作用。
  void close() {
    if (_closed) return;
    _closed = true;
    if (!_done.isCompleted) _done.complete();
    _peer.notify(StreamMethods.done, {'stream': id});
  }

  /// 对端取消了这条流（它不再需要数据）。
  void _cancelled() {
    _closed = true;
    if (!_done.isCompleted) _done.complete();
  }
}

/// 流的管理：开流、登记入流、把通知分派过去。
class Streams {
  Streams(this._peer) {
    _peer.notificationHandlers
      ..[StreamMethods.data] = _onData
      ..[StreamMethods.done] = _onDone
      ..[StreamMethods.error] = _onError
      ..[StreamMethods.cancel] = _onCancel;
  }

  final RpcPeer _peer;

  /// 本端开的流（用来防编号重复与收尾）。
  final Map<int, OutgoingStream> _outgoing = {};

  /// 对端开的流，在本端读。
  final Map<int, IncomingStream> _incoming = {};

  /// 编号还没登记时先到的数据与结束信号。
  ///
  /// **这是必需的**：开流的一方在「开启结果」发出之前就已经在写数据了
  /// （终端输出、指标第一轮都是）。接收方在拿到编号之前不知道这些数据
  /// 属于谁，不缓存就会丢掉开头——终端表现为前几屏空白，一次性快照
  /// 表现为永远等不到数据。
  final Map<int, List<_Buffered>> _early = {};

  /// 每条流最多先收多少字节，防止对端狂发把内存撑爆。
  static const _maxEarlyBytes = 4 << 20;

  int _nextId = 0;

  /// 开一条流。编号随开启它的结果告诉对端。
  OutgoingStream open(String kind) {
    final stream = OutgoingStream._(++_nextId, kind, _peer);
    _outgoing[stream.id] = stream;
    return stream;
  }

  /// 登记一条对端开的流。顺序很重要：**先登记再生效**，否则第一批数据
  /// 会在登记之前到达而被丢弃（agent 在 `pty.open` 的答复发出之前就已
  /// 开始写终端输出了）。
  IncomingStream register(int id, {String kind = 'unknown'}) {
    final stream = IncomingStream._(id, kind, this);
    _incoming[id] = stream;
    // 补投在登记之前就到达的数据与结束信号，顺序保持不变。
    final early = _early.remove(id);
    if (early != null) {
      for (final item in early) {
        switch (item) {
          case _EarlyData(:final bytes):
            stream._add(bytes);
          case _EarlyDone():
            stream._end();
            _incoming.remove(id);
        }
      }
    }
    return stream;
  }

  /// 对端的流；没有返回 null。
  IncomingStream? incoming(int id) => _incoming[id];

  /// 收尾所有流（连接断开时）。
  ///
  /// 注意：`addError` 到一条**没有监听者**的流上会变成未捕获异常把进程
  /// 带崩。所以只发给有监听者的流，其余的安静关闭。
  void failAll(Object error) {
    for (final stream in [..._incoming.values]) {
      stream._fail(error);
    }
    _incoming.clear();
    // 本端开的流：当作被取消，`done` 也要完成——否则等服务它的定时器/
    // 读循环会一直挂到进程退出。
    for (final stream in [..._outgoing.values]) {
      stream._cancelled();
    }
    _outgoing.clear();
  }

  void _drop(int id) {
    _incoming.remove(id)?._end();
    _outgoing.remove(id)?._cancelled();
  }

  void _onData(Object? params) {
    final id = _idOf(params);
    final data = params is Map ? params['data'] : null;
    if (id == null || data is! String) return;
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      _incoming[id]?._fail(
        const FormatException('流数据不是合法的 base64'),
      );
      _incoming.remove(id);
      return;
    }
    final stream = _incoming[id];
    if (stream == null) {
      _buffer(id, _EarlyData(bytes));
      return;
    }
    stream._add(bytes);
  }

  /// 暂存还没登记的流的消息。
  void _buffer(int id, _Buffered item) {
    final list = _early.putIfAbsent(id, () => []);
    if (item is _EarlyData) {
      final buffered = list
          .whereType<_EarlyData>()
          .fold<int>(0, (sum, e) => sum + e.bytes.length);
      if (buffered + item.bytes.length > _maxEarlyBytes) return;
    }
    list.add(item);
  }

  void _onDone(Object? params) {
    final id = _idOf(params);
    if (id == null) return;
    final stream = _incoming.remove(id);
    if (stream != null) {
      stream._end();
    } else {
      _buffer(id, const _EarlyDone());
    }
  }

  void _onError(Object? params) {
    final id = _idOf(params);
    if (id == null) return;
    final raw = params is Map ? params['error'] : null;
    final error = raw is Map
        ? RpcError.fromJson(raw.cast<String, Object?>()).toException()
        : const RemoteStreamFailure();
    _incoming.remove(id)?._fail(error);
  }

  void _onCancel(Object? params) {
    final id = _idOf(params);
    if (id != null) _drop(id);
  }

  static int? _idOf(Object? params) {
    final id = params is Map ? params['stream'] : null;
    return id is num ? id.toInt() : null;
  }
}

/// 远端的流报错，本地没有更具体的类型。
class RemoteStreamFailure implements Exception {
  const RemoteStreamFailure();

  @override
  String toString() => '远端流出错';
}

/// 对端开的一条流，在本端读。
class IncomingStream {
  IncomingStream._(this.id, this.kind, this._streams);

  final int id;
  final String kind;
  final Streams _streams;

  final StreamController<Uint8List> _bytes = StreamController<Uint8List>();

  /// 已收到的字节数。
  int received = 0;

  /// 对端发来的字节，按顺序。
  Stream<Uint8List> get bytes => _bytes.stream;

  /// 流结束时完成（正常结束或出错）。
  Future<void> get done => _bytes.done;

  bool get closed => _bytes.isClosed;

  void _add(Uint8List data) {
    if (_bytes.isClosed) return;
    received += data.length;
    _bytes.add(data);
  }

  void _end() {
    if (_bytes.isClosed) return;
    unawaited(_bytes.close());
  }

  void _fail(Object error) {
    if (_bytes.isClosed) return;
    if (_bytes.hasListener) _bytes.addError(error);
    unawaited(_bytes.close());
  }

  /// 让对端别再发了。
  void cancel() {
    if (_bytes.isClosed) return;
    _streams._peer.notify(StreamMethods.cancel, {'stream': id});
    _end();
  }
}

/// 未登记前先收到的消息。
sealed class _Buffered {
  const _Buffered();
}

final class _EarlyData extends _Buffered {
  const _EarlyData(this.bytes);

  final Uint8List bytes;
}

final class _EarlyDone extends _Buffered {
  const _EarlyDone();
}
