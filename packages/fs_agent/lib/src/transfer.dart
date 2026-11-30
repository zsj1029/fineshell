/// 分块读写与遍历：大文件、整个目录的传输。
///
/// 为什么需要它们：`fs.read`/`fs.write` 把整个文件放进一条 JSON，几百 MB
/// 的文件会让内存和 base64 编码都撑不住。这里改成：
///
/// - **读**：agent 开一条流，按块推（`fs.readStream`），不需要客户端催；
/// - **写**：客户端用 `fs.writeChunk` 逐块送，最后由 `fs.closeStream` 收尾。
///
/// 写比读多一步是**有意的**：写要把数据落盘，让客户端按自己的节奏推，
/// 才能做进度与取消；读由 agent 主动推更简单，客户端只管收。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';

/// 一次上传：临时文件 + 它的 sink + 已写字节数。
class _WriteStream {
  _WriteStream(this.file, this.temporary, this.sink);

  final String file;
  final File temporary;
  final IOSink sink;
  int written = 0;
}

class TransferService {
  TransferService({
    required this.peer,
    required this.streams,
    this.chunkSize = 512 * 1024,
    this.maxWriteBytes = 64 << 30,
    this.isLinked,
  });

  final RpcPeer peer;
  final Streams streams;

  /// 传输通不通。读大文件、递归遍历时靠它暂停：
  /// 断线期间读出来的每一块都会堆进通道的未确认队列。
  final bool Function()? isLinked;

  bool get linked => isLinked?.call() ?? true;

  /// 断线时等一会儿再看，别空转。
  ///
  /// 同时看 [stream]：请求返回后 [RpcCall] 已经不再被追踪，客户端取消
  /// 流（`stream/cancel`）不会让 `call.isCancelled` 变真；只看它会在断线
  /// 且被取消时永远挂住。
  Future<void> _waitForLink(RpcCall call, OutgoingStream stream) async {
    while (!linked && !call.isCancelled && !stream.closed) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  /// 每次读多大的块。512 KiB 是 base64 后约 680 KiB 一行，远小于常见
  /// 的帧上限，也足够摊薄 JSON 编码开销。
  final int chunkSize;

  /// 单次上传的总字节上限，防止把磁盘写满。
  final int maxWriteBytes;

  final Map<int, _WriteStream> _writes = {};
  int _nextWrite = 0;

  /// 读：开一条流，agent 按块往外推。
  Future<Object?> readStream(Object? params, RpcCall call) async {
    final path = _requirePath(params, 'fs.readStream');
    final file = File(path);
    if (!await file.exists()) throw FileNotFoundFailure(path);
    final length = await file.length();

    final stream = streams.open('file');
    // 异步推，立刻把流编号还给客户端——否则大文件会卡住请求。
    unawaited(_pump(file, stream, call));
    return {'streamId': stream.id, 'size': length, 'path': path};
  }

  Future<void> _pump(File file, OutgoingStream stream, RpcCall call) async {
    RandomAccessFile? handle;
    var offset = 0;
    try {
      handle = await file.open();
      while (!call.isCancelled && !stream.closed) {
        await _waitForLink(call, stream);
        if (call.isCancelled || stream.closed) break;
        final chunk = await handle.read(chunkSize);
        if (chunk.isEmpty) break;
        stream.add(chunk);
        offset += chunk.length;
      }
      stream.close();
    } on FileSystemException catch (error) {
      stream.close();
      // 流已经开始发了，错误只能通过日志告知；客户端靠「收到的字节数
      // 少于 size」发现。
      stderr.writeln('[fs-agent] 读 $file 失败：$error（已发 $offset 字节）');
    } finally {
      await handle?.close();
    }
  }

  /// 写：开一条流，之后用 [writeChunk] 送数据。
  Future<Object?> writeStream(Object? params, RpcCall call) async {
    final map = _asMap(params, 'fs.writeStream');
    final path = map['path'];
    if (path is! String || path.isEmpty) {
      throw const RpcError(RpcError.invalidParams, 'fs.writeStream 需要 path');
    }
    final size = (map['size'] as num?)?.toInt();
    if (size != null && size > maxWriteBytes) {
      throw FileTooLargeFailure(path, size);
    }

    final file = File(path);
    await file.parent.create(recursive: true);
    // 先写临时文件再改名：传一半失败不会留下半个文件。
    final temporary = File('$path.fs-part');
    final sink = temporary.openWrite();

    final id = ++_nextWrite;
    _writes[id] = _WriteStream(path, temporary, sink);
    return {'streamId': id};
  }

  /// 送一块数据。
  Future<Object?> writeChunk(Object? params, RpcCall call) async {
    final map = _asMap(params, 'fs.writeChunk');
    final id = (map['streamId'] as num?)?.toInt();
    final data = map['data'];
    if (id == null || data is! String) {
      throw const RpcError(
        RpcError.invalidParams,
        'fs.writeChunk 需要 streamId 与 base64 的 data',
      );
    }
    final write = _writes[id];
    if (write == null) {
      throw const RpcError(
        RpcError.invalidParams,
        '没有这条写流',
        data: {'type': 'noStream'},
      );
    }
    final sink = write.sink;
    final Uint8List bytes;
    try {
      bytes = base64Decode(data);
    } on FormatException {
      throw const RpcError(RpcError.invalidParams, 'data 不是合法的 base64');
    }
    if (write.written + bytes.length > maxWriteBytes) {
      await _failWrite(id);
      throw FileTooLargeFailure(write.file, write.written + bytes.length);
    }
    sink.add(bytes);
    write.written += bytes.length;
    return {'written': write.written};
  }

  /// 结束写流：flush、改名就位。
  Future<Object?> closeStream(Object? params, RpcCall call) async {
    final map = _asMap(params, 'fs.closeStream');
    final id = (map['streamId'] as num?)?.toInt();
    final write = id == null ? null : _writes.remove(id);
    if (write == null) {
      throw const RpcError(
        RpcError.invalidParams,
        '没有这条写流',
        data: {'type': 'noStream'},
      );
    }
    try {
      await write.sink.flush();
      await write.sink.close();
      await write.temporary.rename(write.file);
      return {'path': write.file, 'size': write.written};
    } on FileSystemException catch (error) {
      await _cleanup(write.temporary);
      throw _wrap(error, write.file);
    }
  }

  /// 放弃写流：删掉临时文件，不留痕迹。
  Future<Object?> abortStream(Object? params, RpcCall call) async {
    final map = _asMap(params, 'fs.abortStream');
    final id = (map['streamId'] as num?)?.toInt();
    if (id != null) await _failWrite(id);
    return null;
  }

  /// 递归遍历：以流返回每一项，客户端边收边显示。
  Future<Object?> walk(Object? params, RpcCall call) async {
    final path = _requirePath(params, 'fs.walk');
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) throw FileNotFoundFailure(path);

    final stream = streams.open('walk');
    unawaited(_pumpWalk(path, stream, call));
    return {'streamId': stream.id};
  }

  Future<void> _pumpWalk(
    String root,
    OutgoingStream stream,
    RpcCall call,
  ) async {
    try {
      // 根目录本身也报一项（客户端要靠它知道根是目录、以及它的属性），
      // 但**类型必须按真实情况判**：`File(root).stat()` 对目录也能返回，
      // 早先直接传 `isDirectory: false` 会让客户端把根当成文件。
      final type = await FileSystemEntity.type(root, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        throw FileNotFoundFailure(root);
      }
      final isDirectory = type == FileSystemEntityType.directory;
      final rootStat = await (isDirectory ? Directory(root) : File(root))
          .stat();

      stream.addText(jsonEncode(_entry(root, rootStat, isDirectory).toJson()));
      stream.addText('\n');

      // 文件不是目录：只报它自己一项，不往下遍历。
      if (!isDirectory) return;

      await for (final entity in Directory(
        root,
      ).list(recursive: true, followLinks: false)) {
        if (call.isCancelled || stream.closed) break;
        await _waitForLink(call, stream);
        if (call.isCancelled || stream.closed) break;
        final stat = await entity.stat();
        // 类型用 `type`（不跟随链接）判，不要用 stat.type：对符号链接
        // stat 会跟随到目标，于是「指向目录的链接」被当成目录删两次。
        final entityType = await FileSystemEntity.type(
          entity.path,
          followLinks: false,
        );
        stream.addText(
          jsonEncode(
            _entry(
              entity.path,
              stat,
              entityType == FileSystemEntityType.directory,
            ).toJson(),
          ),
        );
        stream.addText('\n');
      }
    } on FileSystemException catch (error) {
      stderr.writeln('[fs-agent] 遍历 $root 失败：$error');
    } finally {
      stream.close();
    }
  }

  static FileEntry _entry(String path, FileStat stat, bool isDirectory) =>
      FileEntry(
        name: path.split(Platform.pathSeparator).last,
        path: path,
        isDirectory: isDirectory,
        size: isDirectory ? 0 : stat.size,
        modified: stat.modified,
        mode: Platform.isWindows ? null : stat.mode & 0xFFF,
      );

  Future<void> _failWrite(int id) async {
    final write = _writes.remove(id);
    try {
      await write?.sink.close();
    } on Object {
      // 已经坏了。
    }
    if (write != null) await _cleanup(write.temporary);
  }

  static Future<void> _cleanup(File temporary) async {
    try {
      if (await temporary.exists()) await temporary.delete();
    } on FileSystemException {
      // 忽略。
    }
  }

  /// 收尾（连接断开时）：未完成的写流都删掉临时文件。
  Future<void> shutdown() async {
    for (final id in [..._writes.keys]) {
      await _failWrite(id);
    }
  }

  Map<String, RpcHandler> handlers() => {
    Methods.fsReadStream: readStream,
    Methods.fsWriteStream: writeStream,
    Methods.fsWriteChunk: writeChunk,
    Methods.fsCloseStream: closeStream,
    Methods.fsAbortStream: abortStream,
    Methods.fsWalk: walk,
  };

  static String _requirePath(Object? params, String method) {
    final map = _asMap(params, method);
    final path = map['path'];
    if (path is! String || path.isEmpty) {
      throw RpcError(RpcError.invalidParams, '$method 需要 path');
    }
    return path;
  }

  static Map<String, Object?> _asMap(Object? params, String method) {
    if (params is Map) return params.cast<String, Object?>();
    throw RpcError(RpcError.invalidParams, '$method 需要对象参数');
  }

  /// 把文件系统异常转成两端都能辨认的业务异常（与 FileService 一致）。
  static Exception _wrap(FileSystemException error, String path) {
    final code = error.osError?.errorCode;
    return switch (code) {
      2 || 3 => FileNotFoundFailure(path),
      13 => PermissionFailure(path),
      17 => AlreadyExistsFailure(path),
      _ => RemoteException(
        error.message.isEmpty ? '$path: $error' : error.message,
        type: error.runtimeType.toString(),
      ),
    };
  }
}
