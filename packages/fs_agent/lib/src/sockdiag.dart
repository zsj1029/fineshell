/// 内核的 TCP 套接字表：通过 netlink `sock_diag` 直接读取（`ss` 底下用的就是这个接口），
/// 不起子进程。
///
/// 每条记录带：状态、两端地址与端口、socket inode（用来找到属主进程），以及
/// `tcp_info` 里的累计收发字节数。解析部分是纯函数，可以不起内核来测试。
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const _afNetlink = 16;
const _sockRaw = 3;
const _netlinkSockDiag = 4;
const _sockDiagByFamily = 20;
const _nlmFDump = 0x301; // NLM_F_REQUEST | NLM_F_ROOT | NLM_F_MATCH
const _nlmsgError = 2;
const _nlmsgDone = 3;
const _nlmsgHdrLen = 16;
const _inetDiagReqLen = 56;
const _inetDiagMsgLen = 72;
const _inetDiagInfo = 2; // INET_DIAG_INFO：属性里放 tcp_info
const _extInfo = 1 << (_inetDiagInfo - 1);
const _afInet = 2;
const _afInet6 = 10;
const _ipprotoTcp = 6;
const _recvBufferSize = 64 * 1024;

/// TCP 状态（include/net/tcp_states.h）。
const tcpEstablished = 1;
const tcpListen = 10;

/// `tcp_info` 中累计字节数的偏移（include/uapi/linux/tcp.h，Linux 4.1 起存在）。
/// `bytes_received` 是内核收到的字节（客户端发来的），`bytes_sent` 是发出去的字节。
const _offBytesReceived = 128;
const _offBytesSent = 200;
const _tcpInfoMinLen = _offBytesSent + 8;

/// 一条 TCP 套接字。
class TcpSocket {
  const TcpSocket({
    required this.family,
    required this.state,
    required this.localAddress,
    required this.localPort,
    required this.remoteAddress,
    required this.remotePort,
    required this.inode,
    required this.uid,
    required this.bytesReceived,
    required this.bytesSent,
  });

  /// [_afInet] 或 [_afInet6]。
  final int family;
  final int state;
  final String localAddress;
  final int localPort;
  final String remoteAddress;
  final int remotePort;

  /// socket 的 inode：`/proc/<pid>/fd` 里的 `socket:[inode]` 用它找到属主进程。
  final int inode;
  final int uid;

  /// 内核收到的累计字节（对被管理的机器来说是「上传」：客户端发来的）。
  final int bytesReceived;

  /// 内核发出去的累计字节（「下载」：发给客户端的）。
  final int bytesSent;

  bool get isListen => state == tcpListen;
  bool get isEstablished => state == tcpEstablished;
}

/// 一段应答解析的结果。[done] 为真表示这次导出已经结束（收到 NLMSG_DONE）。
class SockDiagChunk {
  const SockDiagChunk(this.sockets, {required this.done});
  final List<TcpSocket> sockets;
  final bool done;
}

/// 解析一段 netlink 应答（一个 recv 返回的数据报里可能有多条消息）。
///
/// 内核返回的错误（NLMSG_ERROR）会抛出 [StateError]，带上 errno。
SockDiagChunk parseSockDiagChunk(Uint8List chunk) {
  final data = ByteData.sublistView(chunk);
  final sockets = <TcpSocket>[];
  var done = false;
  var offset = 0;
  while (offset + _nlmsgHdrLen <= chunk.length) {
    final length = data.getUint32(offset, Endian.little);
    final type = data.getUint16(offset + 4, Endian.little);
    if (length < _nlmsgHdrLen || offset + length > chunk.length) break;
    if (type == _nlmsgDone) {
      done = true;
      break;
    }
    if (type == _nlmsgError) {
      final errno = -data.getInt32(offset + _nlmsgHdrLen, Endian.little);
      throw StateError('sock_diag 返回错误 errno=$errno');
    }
    if (type == _sockDiagByFamily) {
      final socket = _parseMessage(
        chunk,
        data,
        offset + _nlmsgHdrLen,
        offset + length,
      );
      if (socket != null) sockets.add(socket);
    }
    offset += _align4(length);
  }
  return SockDiagChunk(sockets, done: done);
}

/// 一条 `inet_diag_msg`（+ 属性）。[start] 指向 inet_diag_msg 的开头。
///
/// 只保留**监听**与**已建立**两种状态：其余（TIME_WAIT、FIN_WAIT、CLOSE 等）
/// 界面上不显示，忙的机器上却可能有几千条——为它们建对象、解析地址会把
/// 每次刷新的分配量推高好几倍（真机实测：不过滤时反复刷新，堆会停在近百 MB）。
TcpSocket? _parseMessage(Uint8List chunk, ByteData data, int start, int end) {
  if (start + _inetDiagMsgLen > end) return null;
  final family = chunk[start];
  final state = chunk[start + 1];
  if (state != tcpListen && state != tcpEstablished) return null;
  final srcPort = data.getUint16(start + 4, Endian.big);
  final dstPort = data.getUint16(start + 6, Endian.big);
  final addressLength = family == _afInet6 ? 16 : 4;
  final src = chunk.sublist(start + 8, start + 8 + addressLength);
  final dst = chunk.sublist(start + 24, start + 24 + addressLength);
  final uid = data.getUint32(start + 64, Endian.little);
  final inode = data.getUint32(start + 68, Endian.little);

  var bytesReceived = 0;
  var bytesSent = 0;
  var attr = start + _inetDiagMsgLen;
  while (attr + 4 <= end) {
    final attrLength = data.getUint16(attr, Endian.little);
    final attrType = data.getUint16(attr + 2, Endian.little);
    if (attrLength < 4 || attr + attrLength > end) break;
    if (attrType == _inetDiagInfo) {
      final payload = attr + 4;
      final payloadLength = attrLength - 4;
      if (payloadLength >= _tcpInfoMinLen) {
        bytesReceived = data.getUint64(
          payload + _offBytesReceived,
          Endian.little,
        );
        bytesSent = data.getUint64(payload + _offBytesSent, Endian.little);
      }
    }
    attr += _align4(attrLength);
  }

  return TcpSocket(
    family: family,
    state: state,
    localAddress: InternetAddress.fromRawAddress(Uint8List.fromList(src))
        .address,
    localPort: srcPort,
    remoteAddress: InternetAddress.fromRawAddress(Uint8List.fromList(dst))
        .address,
    remotePort: dstPort,
    inode: inode,
    uid: uid,
    bytesReceived: bytesReceived,
    bytesSent: bytesSent,
  );
}

int _align4(int n) => (n + 3) & ~3;

/// 构造导出请求：nlmsghdr + inet_diag_req_v2（列出全部状态的 TCP 套接字）。
Uint8List buildDumpRequest(int family) {
  final total = _nlmsgHdrLen + _inetDiagReqLen;
  final bytes = Uint8List(total);
  final data = ByteData.sublistView(bytes);
  data.setUint32(0, total, Endian.little);
  data.setUint16(4, _sockDiagByFamily, Endian.little);
  data.setUint16(6, _nlmFDump, Endian.little);
  data.setUint32(8, 1, Endian.little); // seq
  data.setUint32(12, 0, Endian.little); // pid（交给内核）
  bytes[16] = family;
  bytes[17] = _ipprotoTcp;
  bytes[18] = _extInfo; // 要 tcp_info
  // 只要 LISTEN 与 ESTABLISHED：状态位掩码，bit i 对应状态 i。
  data.setUint32(20, (1 << tcpListen) | (1 << tcpEstablished), Endian.host);
  return bytes;
}

// ---- 系统调用（Linux）----

typedef _SocketNative = Int32 Function(Int32, Int32, Int32);
typedef _SocketDart = int Function(int, int, int);
typedef _IoNative = IntPtr Function(Int32, Pointer<Void>, IntPtr, Int32);
typedef _IoDart = int Function(int, Pointer<Void>, int, int);
typedef _CloseNative = Int32 Function(Int32);
typedef _CloseDart = int Function(int);

/// 导出内核里的 TCP 套接字。只在 Linux 上可用。
abstract final class SockDiag {
  static _SocketDart? _socket;
  static _IoDart? _send;
  static _IoDart? _recv;
  static _CloseDart? _close;

  static void _bind() {
    if (_socket != null) return;
    final lib = DynamicLibrary.process();
    _socket = lib.lookupFunction<_SocketNative, _SocketDart>('socket');
    _send = lib.lookupFunction<_IoNative, _IoDart>('send');
    _recv = lib.lookupFunction<_IoNative, _IoDart>('recv');
    _close = lib.lookupFunction<_CloseNative, _CloseDart>('close');
  }

  /// 导出指定地址族（[_afInet] 或 [_afInet6]）的全部 TCP 套接字。
  static List<TcpSocket> dumpTcp(int family) {
    if (!Platform.isLinux) {
      throw UnsupportedError('sock_diag 只在 Linux 上可用');
    }
    _bind();
    final fd = _socket!(_afNetlink, _sockRaw, _netlinkSockDiag);
    if (fd < 0) throw const OSError('socket(NETLINK_SOCK_DIAG) 失败');
    final request = buildDumpRequest(family);
    final requestBuffer = malloc<Uint8>(request.length);
    final recvBuffer = malloc<Uint8>(_recvBufferSize);
    try {
      requestBuffer.asTypedList(request.length).setAll(0, request);
      if (_send!(fd, requestBuffer.cast<Void>(), request.length, 0) < 0) {
        throw const OSError('send 失败');
      }
      final sockets = <TcpSocket>[];
      while (true) {
        final n = _recv!(fd, recvBuffer.cast<Void>(), _recvBufferSize, 0);
        if (n <= 0) throw const OSError('recv 失败');
        // 复制一份：recvBuffer 会被下一次 recv 覆盖。
        final chunk = Uint8List.fromList(recvBuffer.asTypedList(n));
        final parsed = parseSockDiagChunk(chunk);
        sockets.addAll(parsed.sockets);
        if (parsed.done) break;
      }
      return sockets;
    } finally {
      _close!(fd);
      malloc.free(requestBuffer);
      malloc.free(recvBuffer);
    }
  }

  static int get afInet => _afInet;
  static int get afInet6 => _afInet6;
}
