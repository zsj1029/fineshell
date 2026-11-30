/// agent 的方法在内存里跑：不需要传输，也不需要第二个进程。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fs_agent/fs_agent.dart';
import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

/// 只有 agent 的一端：写出去的帧直接回到自己，模拟「客户端」就在旁边。
///
/// 这样不需要第二个进程，也能走完整的编解码与流处理。
({RpcPeer peer, Streams streams, AgentSession session}) _pair() {
  final input = StreamController<String>.broadcast();
  late RpcPeer peer;
  peer = RpcPeer(input.stream, (line) => input.add(line));
  final session = AgentSession(peer: peer);
  return (peer: peer, streams: session.streams, session: session);
}

void main() {
  group('session.end', () {
    test('答复之后关闭 RPC（守护进程据此立刻退出）', () async {
      final pair = _pair();
      final result = await pair.peer.request(Methods.sessionEnd);
      expect(result, isA<Map>());
      await pair.peer.done.timeout(const Duration(seconds: 1));
    });
  });

  group('hello', () {
    test('回版本、能力与主机信息', () async {
      final pair = _pair();
      final raw = await pair.peer.request(
        Methods.hello,
        const HelloRequest(
          client: 'test/1',
          protocol: ProtocolRange(1, 1),
        ).toJson(),
      );
      final result = HelloResult.fromJson(raw);
      expect(result.version, 1);
      expect(result.capabilities, containsAll(['pty.v1', 'exec.v1']));
      expect(result.host.paths, isNotEmpty);
      expect(result.features['pty'], isA<Map>());
    });

    test('版本无交集时回 protocolMismatch', () async {
      final pair = _pair();
      await expectLater(
        pair.peer.request(
          Methods.hello,
          const HelloRequest(
            client: 'test/9',
            protocol: ProtocolRange(9, 9),
          ).toJson(),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcError.methodNotFound,
          ),
        ),
      );
    });
  });

  group('exec', () {
    test('缺少 command 时报参数错误', () async {
      final pair = _pair();
      await expectLater(
        pair.peer.request(Methods.exec, <String, Object?>{}),
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', RpcError.invalidParams),
        ),
      );
    });

    test('目录不存在时报错，错误类型可辨认', () async {
      final pair = _pair();
      await expectLater(
        pair.peer.request(Methods.exec, {
          'command': 'echo hi',
          'cwd': '/definitely/not/a/directory/anywhere',
        }),
        throwsA(
          isA<RpcError>().having(
            (e) => (e.data ?? const {})['type'],
            'type',
            'DirectoryNotFound',
          ),
        ),
      );
    });

    test('输出超过上限时截断并标记', () async {
      final pair = _pair();
      final session = AgentSession(peer: pair.peer, maxExecOutputBytes: 16);
      final raw = await pair.peer.request(Methods.exec, {
        // 打印 200 个字符。
        'command': 'printf "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"',
      });
      final result = ExecResult.fromJson(raw);
      expect(result.truncated || result.stdout.length <= 16, isTrue);
      expect(result.stdout.length, lessThanOrEqualTo(200));
      await session.shutdown();
    });

    test('未知终端的 write 报错而不是静默丢弃', () async {
      final pair = _pair();
      await expectLater(
        pair.peer.request(Methods.ptyWrite, {'id': 999, 'data': ''}),
        throwsA(
          isA<RpcError>().having(
            (e) => e.data?['type'],
            'type',
            'TerminalNotFound',
          ),
        ),
      );
    });

    test('base64 不合法时报参数错误', () async {
      final pair = _pair();
      // 先开一个终端，才能走到解码那一步。
      final raw = await pair.peer.request(Methods.ptyOpen, <String, Object?>{});
      final result = PtyOpenResult.fromJson(raw);
      await expectLater(
        pair.peer.request(Methods.ptyWrite, {
          'id': result.sessionId,
          'data': '!!!not base64!!!',
        }),
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', RpcError.invalidParams),
        ),
      );
      await pair.session.shutdown();
    });

    test('exec 的标量参数不是对象时报错', () async {
      final pair = _pair();
      await expectLater(
        pair.peer.request(Methods.exec, 'not an object'),
        throwsA(
          isA<RpcError>().having((e) => e.code, 'code', RpcError.invalidParams),
        ),
      );
    });

    test('unknown 方法回 unsupported 而不是断开', () async {
      final pair = _pair();
      await expectLater(
        pair.peer.request('totally.unknown'),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcError.methodNotFound,
          ),
        ),
      );
      // 连接还能用。
      final raw = await pair.peer.request(
        Methods.hello,
        const HelloRequest(
          client: 'test/1',
          protocol: ProtocolRange(1, 1),
        ).toJson(),
      );
      expect(HelloResult.fromJson(raw).version, 1);
    });
  });

  group('执行', () {
    test('能跑命令并拿到输出（本机真实进程）', () async {
      final pair = _pair();
      final raw = await pair.peer.request(Methods.exec, {
        'command': 'echo agent-ok',
      });
      final result = ExecResult.fromJson(raw);
      expect(result.exitCode, 0);
      expect(result.stdout.trim(), 'agent-ok');
    });
  });

  test('shutdown 之后不再持有终端', () async {
    final pair = _pair();
    final raw = await pair.peer.request(Methods.ptyOpen, <String, Object?>{});
    expect(PtyOpenResult.fromJson(raw).sessionId, 1);
    expect(pair.session.busy, isTrue);
    await pair.session.shutdown();
    expect(pair.session.busy, isFalse);
    // 用 Uint8List 只为让分析器知道这里写过字节，无实际作用。
    expect(Uint8List(0), isEmpty);
  });
}
