import 'dart:async';

import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

/// 流在通道结束时必须把 `done` 完成：服务端的指标定时器、大文件读循环
/// 靠它判断“别再产数据了”。
void main() {
  ({RpcPeer peer, Streams streams}) makePair() {
    final input = StreamController<String>.broadcast();
    late RpcPeer peer;
    peer = RpcPeer(input.stream, (line) => input.add(line));
    return (peer: peer, streams: Streams(peer));
  }

  test('failAll 结束本端开出的流', () async {
    final pair = makePair();
    final stream = pair.streams.open('test');

    pair.streams.failAll(const RpcClosed());

    expect(stream.closed, isTrue);
    // done 必须在通道结束时完成，否则等它的循环会挂住。
    await stream.done.timeout(const Duration(seconds: 1));
    // 之后再写也不该抛。
    stream.add([1, 2, 3]);
    expect(stream.closed, isTrue);
  });

  test('对端取消也完成 done', () async {
    final pair = makePair();
    final stream = pair.streams.open('test');
    // 模拟对端发 stream/cancel。
    pair.peer.notify('stream/cancel', {'stream': stream.id});

    await stream.done.timeout(const Duration(seconds: 1));
    expect(stream.closed, isTrue);
  });
}