/// 跨端传递的错误：让问到的一方抛出的异常，与答复的一方相同。
///
/// 移植自 BaoCode 的 `rpc_error.dart`（MIT），错误码与 JSON-RPC 对齐。
library;

import 'rpc_peer.dart';

/// 远端失败，本地没有对应类型：保留它说的话和它的类型名。
class RemoteException implements Exception {
  const RemoteException(this.message, {this.type});

  final String message;

  /// 失败在远端的类型名（`FileSystemException` 之类）。
  final String? type;

  @override
  String toString() => message;
}

class RpcError implements Exception {
  const RpcError(this.code, this.message, {this.data});

  factory RpcError.fromJson(Map<String, Object?> json) => RpcError(
    (json['code'] as num?)?.toInt() ?? internalError,
    json['message'] as String? ?? '',
    data: switch (json['data']) {
      final Map data => data.cast<String, Object?>(),
      _ => null,
    },
  );

  /// 把任意异常转成对方能理解的形式。
  ///
  /// 认识的一类带上 `type` 与字段，让对方还原成同一类异常；不认识的保留
  /// 类型名与文字。
  factory RpcError.from(Object error, [StackTrace? stack]) => switch (error) {
    RpcCancelled() => const RpcError(requestCancelled, '已取消'),
    RpcClosed() => const RpcError(disconnected, '连接已断开'),
    RpcError() => error,
    FileNotFoundFailure(:final path) => _typed(error, 'notFound', {
      'path': path,
    }),
    PathIsDirectoryFailure(:final path) => _typed(error, 'notADirectory', {
      'path': path,
    }),
    PermissionFailure(:final path) => _typed(error, 'accessDenied', {
      'path': path,
    }),
    FileTooLargeFailure(:final path, :final size) => _typed(error, 'tooLarge', {
      'path': path,
      'size': size,
    }),
    AlreadyExistsFailure(:final path) => _typed(error, 'exists', {
      'path': path,
    }),
    PtyFailure(:final message, :final detail) => _typed(error, 'pty', {
      'message': message,
      'detail': ?detail,
    }),
    _ => RpcError(
      internalError,
      _describe(error),
      data: {'remoteType': error.runtimeType.toString()},
    ),
  };

  static RpcError _typed(
    Object error,
    String type,
    Map<String, Object?> fields,
  ) => RpcError(applicationError, _describe(error), data: {
    'type': type,
    ...fields,
  });

  /// [error] 的文字，去掉它若以类型名开头的那一段（`FileSystemException: …`）。
  static String _describe(Object error) {
    final text = '$error';
    return text.replaceFirst(RegExp(r'^[A-Z][A-Za-z]*(Exception|Error): '), '');
  }

  static const parseError = -32700;
  static const methodNotFound = -32601;
  static const invalidParams = -32602;
  static const internalError = -32603;

  /// 方法本身的失败，由 `data.type` 进一步分类。
  static const applicationError = -32000;

  /// 调用方取消（LSP 也用这个码）。
  static const requestCancelled = -32800;

  /// 连接断了，请求没有完成。
  static const disconnected = -32003;

  /// 不认识的方法（新客户端打到老 agent）。
  static const unsupported = -32601;

  final int code;
  final String message;
  final Map<String, Object?>? data;

  Map<String, Object?> toJson() => {
    'code': code,
    'message': message,
    'data': ?data,
  };

  /// 问到的一方应该抛什么。
  Object toException() {
    if (code == requestCancelled) return const RpcCancelled();
    if (code == disconnected) return const RpcClosed();
    // **协议层的错误保留成 RpcError**：方法不存在、参数不对、协议不匹配
    // ——这些是「调用方用错了」，按 code 判断才有意义。变成 RemoteException
    // 就只剩一句话，调用方没法区分「对端版本旧」和「我传错了参数」。
    if (code == methodNotFound ||
        code == invalidParams ||
        code == parseError ||
        code == internalError) {
      return this;
    }
    final data = this.data ?? const {};
    String path() => data['path'] as String? ?? '';
    String text() => data['message'] as String? ?? message;
    return switch (data['type']) {
      'notFound' => FileNotFoundFailure(path()),
      'notADirectory' => PathIsDirectoryFailure(path()),
      'accessDenied' => PermissionFailure(path()),
      'tooLarge' => FileTooLargeFailure(
        path(),
        (data['size'] as num?)?.toInt() ?? 0,
      ),
      'exists' => AlreadyExistsFailure(path()),
      'pty' => PtyFailure(text(), detail: data['detail'] as String?),
      _ => RemoteException(message, type: data['remoteType'] as String?),
    };
  }

  @override
  String toString() => 'RpcError($code, $message)';
}

// ---- 两端都能辨认的失败。放在这里，agent 与客户端共用同一套。 ----

/// 文件不存在。
class FileNotFoundFailure implements Exception {
  const FileNotFoundFailure(this.path);

  final String path;

  @override
  String toString() => '不存在：$path';
}

/// 路径是目录，不是文件（或反过来）。
class PathIsDirectoryFailure implements Exception {
  const PathIsDirectoryFailure(this.path);

  final String path;

  @override
  String toString() => '不是目录：$path';
}

/// 没有权限。
class PermissionFailure implements Exception {
  const PermissionFailure(this.path);

  final String path;

  @override
  String toString() => '没有权限：$path';
}

/// 文件超过允许的大小。
class FileTooLargeFailure implements Exception {
  const FileTooLargeFailure(this.path, this.size);

  final String path;
  final int size;

  @override
  String toString() => '文件过大：$path（$size 字节）';
}

/// 目标已存在。
class AlreadyExistsFailure implements Exception {
  const AlreadyExistsFailure(this.path);

  final String path;

  @override
  String toString() => '已存在：$path';
}

/// 终端启动或运行失败。
class PtyFailure implements Exception {
  const PtyFailure(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message: $detail';
}
