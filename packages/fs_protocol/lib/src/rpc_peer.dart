/// 行上的 JSON-RPC：一行一个 JSON 对象。
///
/// 移植自 BaoCode 的 `rpc_peer.dart`（MIT）。在 [ResumableChannel] 之上，
/// 所以连接断了又回来，未完成的请求不会丢。
///
/// 双方都能发请求：客户端问 agent（`exec`、`pty.open`），agent 也能问
/// 客户端（弹密码框、问要不要覆盖文件）。
library;

import 'dart:async';
import 'dart:convert';

import 'rpc_error.dart';
import 'resumable_channel.dart';

/// 请求的答复不要了：[cancel] 完成，并且告知了对方（`$/cancel`）。
class RpcCancelled implements Exception {
  const RpcCancelled();

  @override
  String toString() => '已取消';
}

/// 连接在答复到达前结束。
class RpcClosed implements Exception {
  const RpcClosed();

  @override
  String toString() => '到远端的连接已断开';
}

/// 一个正在被答复的请求：问到的一方放弃时 [cancelled] 完成。
class RpcCall {
  RpcCall._(this.method);

  final String method;
  final Completer<void> _cancelled = Completer<void>();

  Future<void> get cancelled => _cancelled.future;
  bool get isCancelled => _cancelled.isCompleted;
}

/// 答复一个请求：返回值会送回；抛出的东西按 [RpcError.from] 转成错误。
typedef RpcHandler = FutureOr<Object?> Function(Object? params, RpcCall call);

typedef NotificationHandler = void Function(Object? params);

class RpcPeer {
  RpcPeer(Stream<String> lines, this._send) {
    _subscription = lines.listen(
      _receive,
      onDone: _closed,
      onError: (Object _) => _closed(),
    );
  }

  final void Function(String line) _send;
  late final StreamSubscription<String> _subscription;
  final Map<int, Completer<Object?>> _pending = {};
  final Map<Object, RpcCall> _calls = {};
  final Completer<void> _done = Completer<void>();
  int _nextId = 0;

  /// 按方法名答复请求。
  final Map<String, RpcHandler> handlers = {};

  /// 按方法名接收通知（不需要答复的消息）。
  final Map<String, NotificationHandler> notificationHandlers = {};

  /// 连接彻底没了（行结束了，或 [close]）。
  Future<void> get done => _done.future;

  bool get isClosed => _done.isCompleted;

  /// 问 [method]，用结果完成，或用对方回的错误完成（见 [RpcError]）。
  /// 让 [cancel] 完成即放弃：这个 Future 以 [RpcCancelled] 失败。
  Future<Object?> request(
    String method, [
    Object? params,
    Future<void>? cancel,
  ]) {
    if (isClosed) return Future<Object?>.error(const RpcClosed());
    final id = ++_nextId;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _write({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': ?params});
    cancel?.then((_) {
      final pending = _pending.remove(id);
      if (pending != null) {
        notify(r'$/cancel', {'id': id});
        pending.completeError(const RpcCancelled());
      }
    });
    return completer.future;
  }

  /// 告知 [method]，不等答复。
  void notify(String method, [Object? params]) {
    if (isClosed) return;
    _write({'jsonrpc': '2.0', 'method': method, 'params': ?params});
  }

  /// 结束连接：未完成的请求以 [RpcClosed] 失败，正在答复的调用被取消。
  void close() {
    unawaited(_subscription.cancel());
    _closed();
  }

  void _write(Map<String, Object?> message) {
    try {
      _send(jsonEncode(message));
    } on Object {
      // 对端没了：_done 会随它的行结束而完成。
    }
  }

  void _closed() {
    if (_done.isCompleted) return;
    _done.complete();
    final pending = [..._pending.values];
    _pending.clear();
    for (final completer in pending) {
      completer.completeError(const RpcClosed());
    }
    for (final call in _calls.values) {
      if (!call._cancelled.isCompleted) call._cancelled.complete();
    }
    _calls.clear();
  }

  void _receive(String line) {
    if (line.trim().isEmpty) return;
    final Object? message;
    try {
      message = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (message is! Map) return;
    final id = message['id'];
    final method = message['method'];
    if (method is String) {
      if (id == null) {
        _notification(method, message['params']);
      } else {
        unawaited(_answer(id as Object, method, message['params']));
      }
      return;
    }
    if (id is! int) return;
    final completer = _pending.remove(id);
    if (completer == null) return;
    final error = message['error'];
    if (error is Map) {
      // 还原成对端抛的**同一类异常**。只抛 RpcError 的话，调用方只能
      // 按 code 猜，而「文件不存在」与「没有权限」都是 applicationError。
      completer.completeError(
        RpcError.fromJson(error.cast<String, Object?>()).toException(),
      );
    } else {
      completer.complete(message['result']);
    }
  }

  void _notification(String method, Object? params) {
    if (method == r'$/cancel') {
      final id = params is Map ? params['id'] : null;
      if (id != null) {
        final call = _calls[id];
        if (call != null && !call._cancelled.isCompleted) {
          call._cancelled.complete();
        }
      }
      return;
    }
    notificationHandlers[method]?.call(params);
  }

  Future<void> _answer(Object id, String method, Object? params) async {
    final handler = handlers[method];
    if (handler == null) {
      // 不认识的方法回错误，**不断开连接**——新旧版本因此能长期共存。
      _write({
        'jsonrpc': '2.0',
        'id': id,
        'error': const RpcError(
          RpcError.methodNotFound,
          '不支持的方法',
        ).toJson(),
      });
      return;
    }
    final call = RpcCall._(method);
    _calls[id] = call;
    Map<String, Object?> answer;
    try {
      // 谁先到算谁；另一个的结果无人关心。
      final work = Future<Object?>.sync(() => handler(params, call))..ignore();
      final cancelled = call.cancelled.then<Object?>(
        (_) => throw const RpcCancelled(),
      )..ignore();
      final result = await Future.any<Object?>([work, cancelled]);
      answer = {'result': result};
    } on Object catch (error, stack) {
      answer = {'error': RpcError.from(error, stack).toJson()};
    } finally {
      _calls.remove(id);
    }
    _write({'jsonrpc': '2.0', 'id': id, ...answer});
  }
}
