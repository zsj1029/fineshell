/// 可续传通道：断线、重连、去重、心跳、静默检测。
///
/// 这些是「拔网线」场景下能否保住会话的全部依据，必须逐条验证。
library;

import 'dart:async';
import 'dart:convert';

import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

/// 一条可编程的传输：能写、能喂字节、能「断掉」。
class TestLink {
  TestLink();

  final _input = StreamController<List<int>>();
  final written = <int>[];

  final _closed = Completer<void>();

  ChannelLink get link => ChannelLink(
    input: _input.stream,
    write: (bytes) => written.addAll(bytes),
    close: () {
      if (!_closed.isCompleted) _closed.complete();
    },
  );

  /// 把 [data] 当成对端发来的字节。
  void feed(String data) {
    if (!_input.isClosed) _input.add(utf8.encode(data));
  }

  /// 往通道里追加一整行（含换行）。
  void feedLine(String line) => feed('$line\n');

  /// 已写出的内容，按行拆开。
  List<String> get writtenLines =>
      utf8.decode(written).split('\n').where((l) => l.isNotEmpty).toList();

  void end() {
    if (!_input.isClosed) unawaited(_input.close());
  }

  bool get closed => _closed.isCompleted;
}

void main() {
  group('握手', () {
    test('连接后先发 H<n>，对端回 H 后才算连通', () async {
      final channel = ResumableChannel(
        heartbeat: const Duration(hours: 1),
      );
      final link = TestLink();
      channel.attach(link.link);

      expect(link.writtenLines, ['H0']);
      expect(channel.linked, isFalse);

      // 对端说它收到了 0 条。
      link.feedLine('H0');
      await Future<void>.delayed(Duration.zero);
      expect(channel.linked, isTrue);
    });

    test('握手前的未知行被忽略（motd、.bashrc 的 echo）', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      final messages = <String>[];
      channel.messages.listen(messages.add);
      channel.attach(link.link);

      link
        ..feed('Welcome to Ubuntu 24.04 LTS\n')
        ..feed('Last login: Mon Nov 27\n')
        ..feed('H0\n');
      await Future<void>.delayed(Duration.zero);

      expect(messages, isEmpty, reason: '启动脚本的输出不该被当成消息');
      expect(channel.linked, isTrue);
    });

    test('对端说 FS-GONE 时通道以 gone 结束', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      channel.attach(link.link);
      link.feedLine(ResumableChannel.goneLine);

      expect(await channel.ended, ChannelEnd.gone);
    });
  });

  group('attachAndWait', () {
    test('握手完成后才返回', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      var done = false;
      final waiting = channel.attachAndWait(link.link).then((_) => done = true);
      await Future<void>.delayed(Duration.zero);
      expect(done, isFalse, reason: '还没收到 H，不能算连上');

      link.feedLine('H0');
      await waiting;
      expect(done, isTrue);
      expect(channel.linked, isTrue);
    });

    test('握手前断线时以 StateError 结束', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      final waiting = channel.attachAndWait(link.link);
      link.end();
      await expectLater(waiting, throwsA(isA<StateError>()));
    });

    test('通道已结束时立即报错并关闭链路', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      channel.close();
      final link = TestLink();
      await expectLater(
        channel.attachAndWait(link.link),
        throwsA(isA<StateError>()),
      );
      expect(link.closed, isTrue);
    });
  });

  group('消息', () {
    test('一条消息往返', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      final messages = <String>[];
      channel.messages.listen(messages.add);
      channel.attach(link.link);
      link.feedLine('H0');
      await Future<void>.delayed(Duration.zero);

      channel.send('hello');
      expect(link.writtenLines, contains(':0|hello'));

      link.feedLine(':0|from-peer');
      await Future<void>.delayed(Duration.zero);
      expect(messages, ['from-peer']);
    });

    test('重复的消息被丢弃（重发是幂等的）', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      final messages = <String>[];
      channel.messages.listen(messages.add);
      channel.attach(link.link);
      link.feedLine('H0');
      await Future<void>.delayed(Duration.zero);

      // 同一条消息送三次：只有第一次算数。
      link
        ..feedLine(':0|once')
        ..feedLine(':0|once')
        ..feedLine(':0|once');
      await Future<void>.delayed(Duration.zero);
      expect(messages, ['once']);
    });

    test('未确认的消息在重连后重发', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final first = TestLink();
      channel.attach(first.link);
      first.feedLine('H0');
      await Future<void>.delayed(Duration.zero);

      channel.send('a');
      channel.send('b');
      // 断线（对端一条都没确认）。
      first.end();
      await Future<void>.delayed(Duration.zero);
      expect(channel.linked, isFalse);
      expect(channel.received, 0);

      // 重连：新链路，对端说自己还是收到 0 条。
      final second = TestLink();
      channel.attach(second.link);
      expect(second.writtenLines.first, 'H0', reason: '先说自己的收信进度');
      second.feedLine('H0');
      await Future<void>.delayed(Duration.zero);

      // a 与 b 都应该被重发。
      expect(second.writtenLines, containsAll([':0|a', ':1|b']));
    });

    test('已确认的消息不再重发', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final first = TestLink();
      channel.attach(first.link);
      first.feedLine('H0');
      await Future<void>.delayed(Duration.zero);

      channel.send('a');
      channel.send('b');
      // 对端说收到了 1 条：a 可以扔掉，b 还要。
      first.feedLine('A1');
      first.end();
      await Future<void>.delayed(Duration.zero);

      final second = TestLink();
      channel.attach(second.link);
      second.feedLine('H1');
      await Future<void>.delayed(Duration.zero);

      final lines = second.writtenLines;
      expect(lines, contains(':1|b'));
      expect(lines, isNot(contains(':0|a')), reason: 'a 已被确认，不该重发');
    });

    test('对端确认的数字不可能时通道以 mismatch 结束', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      channel.attach(link.link);
      // 我们一条都没发，它却说收到 5 条。
      link.feedLine('H5');

      expect(await channel.ended, ChannelEnd.mismatch);
    });
  });

  group('静默检测', () {
    test('超过 silence 没有字节就断开', () async {
      final channel = ResumableChannel(
        heartbeat: const Duration(milliseconds: 30),
        silence: const Duration(milliseconds: 80),
      );
      final link = TestLink();
      channel.attach(link.link);
      link.feedLine('H0');
      await Future<void>.delayed(Duration.zero);
      expect(channel.linked, isTrue);

      // 什么都不发，等它自己发现。
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(channel.linked, isFalse, reason: '静默应当被当成断线');
    });

    test('patient 为真时静默不断开（正在等用户登录）', () async {
      final channel = ResumableChannel(
        heartbeat: const Duration(milliseconds: 30),
        silence: const Duration(milliseconds: 60),
      );
      final input = StreamController<List<int>>();
      final link = ChannelLink(
        input: input.stream,
        write: (_) {},
        close: () {},
        patient: () => true,
      );
      channel.attach(link);
      input.add(utf8.encode('H0\n'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(channel.linked, isTrue, reason: 'patient 时不该因为静默断开');
      await input.close();
    });
  });

  group('溢出', () {
    test('未连接时攒得太多，通道以 overflow 结束', () async {
      final channel = ResumableChannel(
        heartbeat: const Duration(hours: 1),
        maxUnlinked: 10,
      );
      // 没连任何链路，一直发。
      channel.send('12345');
      channel.send('67890');
      channel.send('x');

      expect(await channel.ended, ChannelEnd.overflow);
    });
  });

  group('结束', () {
    test('close 之后不再收发', () async {
      final channel = ResumableChannel(heartbeat: const Duration(hours: 1));
      final link = TestLink();
      final messages = <String>[];
      channel.messages.listen(messages.add);
      channel.attach(link.link);
      link.feedLine('H0');
      await Future<void>.delayed(Duration.zero);

      channel.close();
      expect(channel.isClosed, isTrue);
      expect(await channel.ended, ChannelEnd.closed);

      final writtenBefore = link.written.length;
      channel.send('after close');
      expect(link.written.length, writtenBefore, reason: '关闭后不该再写');
    });
  });
}
