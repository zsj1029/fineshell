/// 文件操作：列目录、读写、增删改、stat。
///
/// 全部以 **agent 进程自己的身份**执行——用户级 agent 就是登录用户的权限，
/// 不做任何提权。读不动的文件就报错，而不是悄悄返回空。
///
/// 安全上的一条硬要求：路径不要做「规范化后仍在某个根之内」这种检查。
/// agent 是对端明确要求才跑起来的工具，它看到的路径就是远端用户的路径；
/// 假装沙箱反而不安全（会给人错误的信任感）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';

/// 一次列目录的结果。
class DirListing {
  const DirListing({required this.path, required this.entries});

  final String path;
  final List<FileEntry> entries;

  Map<String, Object?> toJson() => {
    'path': path,
    'entries': [for (final entry in entries) entry.toJson()],
  };
}

/// 文件操作的服务端实现。
class FileService {
  FileService({this.maxReadBytes = 32 << 20});

  /// 单次 `fs.read` 的大小上限。更大的文件走流式读取。
  final int maxReadBytes;

  Future<Object?> list(Object? params) async {
    final path = _requirePath(params, 'fs.list');
    // 先看类型再用 Directory.stat()：对不存在的路径 stat 返回 notFound
    // 而不抛异常，直接当成「不是目录」会给出误导性的错误。
    final type = await FileSystemEntity.type(path, followLinks: true);
    if (type == FileSystemEntityType.notFound) {
      throw FileNotFoundFailure(path);
    }
    if (type != FileSystemEntityType.directory) {
      throw PathIsDirectoryFailure(path);
    }
    final directory = Directory(path);

    final entries = <FileEntry>[];
    try {
      await for (final entity in directory.list(followLinks: false)) {
        entries.add(await _entryOf(entity));
      }
    } on FileSystemException catch (error) {
      throw _wrap(error, path);
    }

    // 目录在前，同类按名字排（不分大小写，符合大多数文件管理器的习惯）。
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return DirListing(path: path, entries: entries).toJson();
  }

  Future<Object?> stat(Object? params) async {
    final path = _requirePath(params, 'fs.stat');
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw FileNotFoundFailure(path);
    }
    final entity = switch (type) {
      FileSystemEntityType.directory => Directory(path),
      FileSystemEntityType.link => Link(path),
      _ => File(path),
    };
    return (await _entryOf(entity)).toJson();
  }

  /// 读文件内容（文本或二进制都在 `data` 里，按 base64 传）。
  ///
  /// 大于 [maxReadBytes] 时报错并给出大小，让调用方改走流式读取，而不是
  /// 在协议层里传一个可能几百 MB 的 JSON。
  Future<Object?> read(Object? params) async {
    final path = _requirePath(params, 'fs.read');
    final file = File(path);
    // File.length() 对不存在的路径也抛异常，但消息不明确；先判存在。
    if (!await file.exists()) {
      throw FileNotFoundFailure(path);
    }
    final length = await file.length();
    if (length > maxReadBytes) {
      throw FileTooLargeFailure(path, length);
    }
    try {
      final bytes = await file.readAsBytes();
      return {
        'path': path,
        'size': bytes.length,
        'data': base64Encode(bytes),
      };
    } on FileSystemException catch (error) {
      throw _wrap(error, path);
    }
  }

  /// 写文件；父目录不存在时会创建。
  Future<Object?> write(Object? params) async {
    final map = _asMap(params, 'fs.write');
    final path = map['path'];
    if (path is! String || path.isEmpty) {
      throw const RpcError(
RpcError.invalidParams, 'fs.write 需要 path');
    }
    final data = map['data'];
    if (data is! String) {
      throw const RpcError(
RpcError.invalidParams, 'fs.write 需要 base64 的 data');
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw const RpcError(
RpcError.invalidParams, 'data 不是合法的 base64');
    }
    try {
      final file = File(path);
      await file.parent.create(recursive: true);
      // 先写临时文件再改名：写入中途失败不会留下半个文件。
      final temporary = File('$path.fs-tmp');
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(path);
      return {'path': path, 'size': bytes.length};
    } on FileSystemException catch (error) {
      throw _wrap(error, path);
    }
  }

  Future<Object?> mkdir(Object? params) async {
    final path = _requirePath(params, 'fs.mkdir');
    try {
      await Directory(path).create(recursive: true);
      return {'path': path};
    } on FileSystemException catch (error) {
      throw _wrap(error, path);
    }
  }

  Future<Object?> rename(Object? params) async {
    final map = _asMap(params, 'fs.rename');
    final from = map['from'];
    final to = map['to'];
    if (from is! String || to is! String) {
      throw const RpcError(
RpcError.invalidParams, 'fs.rename 需要 from 与 to');
    }
    try {
      final type = await FileSystemEntity.type(from, followLinks: false);
      switch (type) {
        case FileSystemEntityType.directory:
          await Directory(from).rename(to);
        case FileSystemEntityType.link:
          await Link(from).rename(to);
        case FileSystemEntityType.notFound:
          throw FileNotFoundFailure(from);
        default:
          await File(from).rename(to);
      }
      return {'from': from, 'to': to};
    } on FileSystemException catch (error) {
      throw _wrap(error, from);
    }
  }

  Future<Object?> delete(Object? params) async {
    final map = _asMap(params, 'fs.delete');
    final path = map['path'];
    if (path is! String || path.isEmpty) {
      throw const RpcError(
RpcError.invalidParams, 'fs.delete 需要 path');
    }
    final recursive = map['recursive'] as bool? ?? false;
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      switch (type) {
        case FileSystemEntityType.directory:
          await Directory(path).delete(recursive: recursive);
        case FileSystemEntityType.link:
          await Link(path).delete();
        case FileSystemEntityType.notFound:
          throw FileNotFoundFailure(path);
        default:
          await File(path).delete();
      }
      return {'path': path};
    } on FileSystemException catch (error) {
      throw _wrap(error, path);
    }
  }

  /// 给 RPC 用的适配器：本类的方法不关心 [RpcCall]（没有一个支持取消，
  /// 文件操作都很快；大文件由调用方分块）。
  Map<String, RpcHandler> handlers() => {
    Methods.fsList: (params, _) => list(params),
    Methods.fsStat: (params, _) => stat(params),
    Methods.fsRead: (params, _) => read(params),
    Methods.fsWrite: (params, _) => write(params),
    Methods.fsMkdir: (params, _) => mkdir(params),
    Methods.fsRename: (params, _) => rename(params),
    Methods.fsDelete: (params, _) => delete(params),
  };

  /// 家目录与路径风格：客户端拼路径要用。
  static Map<String, Object?> environment() => {
    'home': _home(),
    'paths': Platform.isWindows ? 'windows' : 'posix',
  };

  static String _home() {
    final environment = Platform.environment;
    return Platform.isWindows
        ? (environment['USERPROFILE'] ?? Directory.current.path)
        : (environment['HOME'] ?? Directory.current.path);
  }

  static Future<FileEntry> _entryOf(FileSystemEntity entity) async {
    // 用 `stat`（跟随链接）拿大小与时间，但类型用 `type`（不跟随）判断，
    // 这样链接本身显示成链接，而大小与时间指向目标——和文件管理器一致。
    final stat = await entity.stat();
    final type = await FileSystemEntity.type(
      entity.path,
      followLinks: false,
    );
    return FileEntry(
      name: _basename(entity.path),
      path: entity.path,
      isDirectory: type == FileSystemEntityType.directory,
      isLink: type == FileSystemEntityType.link,
      size: stat.type == FileSystemEntityType.directory ? 0 : stat.size,
      modified: stat.modified,
      mode: Platform.isWindows ? null : stat.mode & 0xFFF,
    );
  }

  static String _basename(String path) {
    final separator = Platform.isWindows ? RegExp(r'[\\/]') : RegExp('/');
    final parts = path.split(separator);
    for (var i = parts.length - 1; i >= 0; i--) {
      if (parts[i].isNotEmpty) return parts[i];
    }
    return path;
  }

  static String _requirePath(Object? params, String method) {
    final map = _asMap(params, method);
    final path = map['path'];
    if (path is! String || path.isEmpty) {
      throw RpcError(
RpcError.invalidParams, '$method 需要 path');
    }
    return path;
  }

  static Map<String, Object?> _asMap(Object? params, String method) {
    if (params is Map) return params.cast<String, Object?>();
    throw RpcError(
RpcError.invalidParams, '$method 需要对象参数');
  }

  /// 把文件系统异常转成两端都能辨认的业务异常。
  ///
  /// 按 errno 分类，而不是按错误消息文字——消息随语言和 libc 变，errno
  /// 是稳定的。
  static Exception _wrap(FileSystemException error, String path) {
    final code = error.osError?.errorCode;
    return switch (code) {
      2 || 3 => FileNotFoundFailure(path), // ENOENT
      13 => PermissionFailure(path), // EACCES
      17 => AlreadyExistsFailure(path), // EEXIST
      _ => error.osError?.message.contains('denied') ?? false
          ? PermissionFailure(path)
          : RemoteException(
              error.message.isEmpty ? '$path: $error' : error.message,
              type: error.runtimeType.toString(),
            ),
    };
  }
}