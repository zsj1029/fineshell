import 'dart:io';
import 'dart:typed_data';

import 'package:fs_agent/src/sockdiag.dart';
import 'package:test/test.dart';

/// 手工拼一条 `sock_diag` 应答：nlmsghdr + inet_diag_msg + INET_DIAG_INFO（tcp_info）。
/// 偏移与内核结构一致：inet_diag_msg 72 字节，tcp_info 里 bytes_received 在 128、
/// bytes_sent 在 200。
Uint8List _message({
  required int family,
  required int state,
  required String src,
  required int sport,
  required String dst,
  required int dport,
  required int inode,
  int uid = 0,
  int bytesReceived = 0,
  int bytesSent = 0,
  bool withInfo = true,
}) {
  final srcBytes = InternetAddress(src).rawAddress;
  final dstBytes = InternetAddress(dst).rawAddress;
  const infoLength = 232;
  final attrLength = withInfo ? 4 + infoLength : 0;
  final total = 16 + 72 + attrLength;
  final b = Uint8List(total);
  final d = ByteData.sublistView(b);
  d.setUint32(0, total, Endian.little);
  d.setUint16(4, 20, Endian.little); // SOCK_DIAG_BY_FAMILY
  d.setUint16(6, 2, Endian.little); // NLM_F_MULTI
  const p = 16;
  b[p] = family;
  b[p + 1] = state;
  d.setUint16(p + 4, sport, Endian.big);
  d.setUint16(p + 6, dport, Endian.big);
  b.setRange(p + 8, p + 8 + srcBytes.length, srcBytes);
  b.setRange(p + 24, p + 24 + dstBytes.length, dstBytes);
  d.setUint32(p + 64, uid, Endian.little);
  d.setUint32(p + 68, inode, Endian.little);
  if (withInfo) {
    const a = p + 72;
    d.setUint16(a, attrLength, Endian.little);
    d.setUint16(a + 2, 2, Endian.little); // INET_DIAG_INFO
    const info = a + 4;
    d.setUint64(info + 128, bytesReceived, Endian.little);
    d.setUint64(info + 200, bytesSent, Endian.little);
  }
  return b;
}

/// NLMSG_DONE：16 字节的结束消息。
Uint8List _done() {
  final b = Uint8List(16);
  final d = ByteData.sublistView(b);
  d.setUint32(0, 16, Endian.little);
  d.setUint16(4, 3, Endian.little);
  return b;
}

/// NLMSG_ERROR，errno 为 [errno]（内核里是负数）。
Uint8List _error(int errno) {
  final b = Uint8List(20);
  final d = ByteData.sublistView(b);
  d.setUint32(0, 20, Endian.little);
  d.setUint16(4, 2, Endian.little);
  d.setInt32(16, errno, Endian.little);
  return b;
}

Uint8List _concat(List<Uint8List> parts) {
  final builder = BytesBuilder();
  for (final part in parts) {
    builder.add(part);
  }
  return builder.toBytes();
}

void main() {
  group('解析 sock_diag 应答', () {
    test('已建立的 IPv4 连接：地址、端口、inode、字节数都对', () {
      final chunk = _concat([
        _message(
          family: 2,
          state: 1,
          src: '10.0.0.2',
          sport: 22,
          dst: '10.0.0.9',
          dport: 44276,
          inode: 987654,
          uid: 0,
          bytesReceived: 1234,
          bytesSent: 5678,
        ),
        _done(),
      ]);
      final result = parseSockDiagChunk(chunk);
      expect(result.done, isTrue);
      final s = result.sockets.single;
      expect(s.localAddress, '10.0.0.2');
      expect(s.localPort, 22);
      expect(s.remoteAddress, '10.0.0.9');
      expect(s.remotePort, 44276);
      expect(s.inode, 987654);
      expect(s.state, 1);
      expect(s.isEstablished, isTrue);
      expect(s.bytesReceived, 1234);
      expect(s.bytesSent, 5678);
    });

    test('监听端口：状态 LISTEN，地址是通配', () {
      final chunk = _concat([
        _message(
          family: 2,
          state: 10,
          src: '0.0.0.0',
          sport: 22,
          dst: '0.0.0.0',
          dport: 0,
          inode: 1,
        ),
        _done(),
      ]);
      final s = parseSockDiagChunk(chunk).sockets.single;
      expect(s.isListen, isTrue);
      expect(s.localAddress, '0.0.0.0');
      expect(s.localPort, 22);
    });

    test('IPv6 地址按 16 字节解析并格式化', () {
      final chunk = _concat([
        _message(
          family: 10,
          state: 10,
          src: '::',
          sport: 443,
          dst: '::',
          dport: 0,
          inode: 2,
        ),
        _done(),
      ]);
      final s = parseSockDiagChunk(chunk).sockets.single;
      expect(s.localAddress, '::');
      expect(s.localPort, 443);
    });

    test('同一个数据报里有多条消息', () {
      final chunk = _concat([
        _message(
          family: 2,
          state: 1,
          src: '10.0.0.2',
          sport: 22,
          dst: '10.0.0.9',
          dport: 1,
          inode: 1,
        ),
        _message(
          family: 2,
          state: 1,
          src: '10.0.0.2',
          sport: 22,
          dst: '10.0.0.8',
          dport: 2,
          inode: 2,
        ),
      ]);
      final result = parseSockDiagChunk(chunk);
      expect(result.done, isFalse);
      expect(result.sockets, hasLength(2));
    });

    test('没有 tcp_info 时字节数为 0，不报错', () {
      final chunk = _concat([
        _message(
          family: 2,
          state: 1,
          src: '10.0.0.2',
          sport: 22,
          dst: '10.0.0.9',
          dport: 1,
          inode: 1,
          withInfo: false,
        ),
        _done(),
      ]);
      final s = parseSockDiagChunk(chunk).sockets.single;
      expect(s.bytesReceived, 0);
      expect(s.bytesSent, 0);
    });

    test('内核返回错误（NLMSG_ERROR）时抛出，带上 errno', () {
      expect(
        () => parseSockDiagChunk(_error(-13)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('errno=13'),
          ),
        ),
      );
    });

    test('TIME_WAIT 等不展示的状态被跳过', () {
      final chunk = _concat([
        _message(
          family: 2,
          state: 6, // TIME_WAIT
          src: '10.0.0.2',
          sport: 80,
          dst: '10.0.0.9',
          dport: 5000,
          inode: 7,
        ),
        _done(),
      ]);
      expect(parseSockDiagChunk(chunk).sockets, isEmpty);
    });

    test('空数据报：没有套接字，也没有结束标志', () {
      final result = parseSockDiagChunk(Uint8List(0));
      expect(result.sockets, isEmpty);
      expect(result.done, isFalse);
    });
  });

  test('导出请求的格式：长度、类型、标志、族、协议、扩展、状态', () {
    final req = buildDumpRequest(2);
    final d = ByteData.sublistView(req);
    expect(req.length, 72);
    expect(d.getUint32(0, Endian.little), 72);
    expect(d.getUint16(4, Endian.little), 20);
    expect(d.getUint16(6, Endian.little), 0x301);
    expect(req[16], 2); // AF_INET
    expect(req[17], 6); // IPPROTO_TCP
    expect(req[18], 2); // INET_DIAG_INFO 的扩展位
    expect(
      d.getUint32(20, Endian.host),
      (1 << 10) | (1 << 1),
    ); // 只要 LISTEN 与 ESTABLISHED
  });

  test('IPv6 请求的族为 10', () {
    expect(buildDumpRequest(10)[16], 10);
  });
}
