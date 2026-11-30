import 'dart:async';
import 'dart:convert';

import 'package:fs_client/fs_client.dart';
import 'package:test/test.dart';

/// 远端探测 / 上传脚本的纯逻辑测试：不需要 ssh，也不跑 agent。
void main() {
  group('平台名', () {
    test('Linux / macOS 的两种架构', () {
      expect(AgentBootstrap.platformOf('Linux', 'x86_64'), 'linux-x64');
      expect(AgentBootstrap.platformOf('Linux', 'aarch64'), 'linux-arm64');
      expect(AgentBootstrap.platformOf('Darwin', 'arm64'), 'darwin-arm64');
      expect(AgentBootstrap.platformOf('Darwin', 'x86_64'), 'darwin-x64');
    });

    test('不认识的系统或架构返回 null', () {
      expect(AgentBootstrap.platformOf('Windows', 'x86_64'), isNull);
      expect(AgentBootstrap.platformOf('Linux', 'mips'), isNull);
    });
  });

  group('远端命令', () {
    final bootstrap = AgentBootstrap(binaries: _Binaries([1, 2, 3, 4]));

    test('脚本作为单个 argv，里面没有会破坏外层引号的字符', () {
      final command = bootstrap.command(sessionId: 'abcd', resume: false);
      expect(command, startsWith("sh -c '"));
      expect(command, endsWith("'"));
      // 外层两个单引号之外不能再有单引号。
      expect(command.split("'").length, 3);
      expect(command, isNot(contains('\\')));
      expect(command, isNot(contains('!')));
      expect(command, isNot(contains('\n')));
    });

    test('带会话 id、版本目录和宽限期', () {
      final command = bootstrap.command(sessionId: 'abcd', resume: false);
      expect(command, contains('--session abcd'));
      expect(command, contains('.finalshell/agent/0.3.9/fs-agent'));
      expect(command, contains('--grace 10800'));
      expect(command, isNot(contains('--resume')));
    });

    test('重连时带 --resume', () {
      final command = bootstrap.command(sessionId: 'abcd', resume: true);
      expect(command, contains('--session abcd --resume'));
    });

    test('清理上一次会话的守护进程，且不会匹配到脚本自己', () {
      final command = bootstrap.command(
        sessionId: 'newid',
        resume: false,
        cleanupId: 'oldid',
      );
      expect(command, contains("oid='oldid'"));
      expect(command, contains(r'--daemon $oid'));
      expect(command, contains(r'.finalshell/run/$oid'));
      // 展开后的模式不能出现在命令行里：pkill -f 会把本脚本也杀掉。
      expect(command, isNot(contains('--daemon oldid')));
    });

    test('不传 cleanupId 时没有清理命令', () {
      final command = bootstrap.command(sessionId: 'abcd', resume: false);
      expect(command, isNot(contains('pkill')));
    });
  });

  group('探测', () {
    test('已有 agent：直接交出后面的协议字节', () async {
      final controller = StreamController<List<int>>();
      final io = BootstrapIo(input: controller.stream, write: (_) {});
      final running = AgentBootstrap(
        binaries: _Binaries([1]),
      ).run(io: io, sessionId: 'abcd', resume: false);

      controller.add(
        utf8.encode('FS-PROBE Linux x86_64\nFS-PRESENT\nH7\n'),
      );
      await controller.close();

      final result = await running;
      expect(result.platform, 'linux-x64');
      expect(result.uploaded, isFalse);
      expect(utf8.decode(await _bytes(result.input)), 'H7\n');
    });

    test('下载杂音被忽略', () async {
      final controller = StreamController<List<int>>();
      final io = BootstrapIo(input: controller.stream, write: (_) {});
      final running = AgentBootstrap(
        binaries: _Binaries([1]),
      ).run(io: io, sessionId: 'abcd', resume: false);

      controller.add(
        utf8.encode(
          'Welcome to Ubuntu!\nFS-PROBE Linux aarch64\n'
          'FS-PRESENT\nH0\n',
        ),
      );
      await controller.close();

      final result = await running;
      expect(result.platform, 'linux-arm64');
      expect(utf8.decode(await _bytes(result.input)), 'H0\n');
    });
  });

  group('上传', () {
    test('缺少 agent 时先传二进制再启动', () async {
      final controller = StreamController<List<int>>();
      final writes = <List<int>>[];
      final io = BootstrapIo(input: controller.stream, write: writes.add);
      final bootstrap = AgentBootstrap(binaries: _Binaries([9, 8, 7, 6]));
      final running = bootstrap.run(
        io: io,
        sessionId: 'abcd',
        resume: false,
      );

      controller.add(
        utf8.encode('FS-PROBE Linux x86_64\nFS-HEADC\nFS-NEED\n'),
      );

      await _until(() => writes.length == 1);
      expect(utf8.decode(writes[0]), 'raw 4\n');

      controller.add(utf8.encode('FS-SEND\n'));
      await _until(() => writes.length == 2);
      expect(writes[1], [9, 8, 7, 6]);

      controller.add(utf8.encode('FS-READY\nH0\n'));
      await controller.close();

      final result = await running;
      expect(result.uploaded, isTrue);
      expect(result.platform, 'linux-x64');
      expect(utf8.decode(await _bytes(result.input)), 'H0\n');
    });

    test('远端有 gzip 时传压缩后的数据', () async {
      final controller = StreamController<List<int>>();
      final writes = <List<int>>[];
      final io = BootstrapIo(input: controller.stream, write: writes.add);
      final bootstrap = AgentBootstrap(binaries: _Binaries([1, 2, 3, 4]));
      final running = bootstrap.run(
        io: io,
        sessionId: 'abcd',
        resume: false,
      );

      controller.add(
        utf8.encode('FS-PROBE Linux x86_64\nFS-GZIP\nFS-HEADC\nFS-NEED\n'),
      );
      await _until(() => writes.length == 1);
      final header = utf8.decode(writes[0]).trim().split(' ');
      expect(header.first, 'gz');
      // 压缩后长度不一定更小，但必须是实际发出的字节数。
      controller.add(utf8.encode('FS-SEND\n'));
      await _until(() => writes.length == 2);
      expect(writes[1].length, int.parse(header[1]));

      controller.add(utf8.encode('FS-READY\n'));
      await controller.close();
      final result = await running;
      expect(result.uploaded, isTrue);
    });

    test('没有该平台的构建时明确报错', () async {
      final controller = StreamController<List<int>>();
      final io = BootstrapIo(input: controller.stream, write: (_) {});
      final running = AgentBootstrap(binaries: _Binaries(null)).run(
        io: io,
        sessionId: 'abcd',
        resume: false,
      );
      controller.add(
        utf8.encode('FS-PROBE Linux x86_64\nFS-HEADC\nFS-NEED\n'),
      );

      await expectLater(running, throwsA(isA<AgentBootstrapException>()));
      await controller.close();
    });

    test('远端没有 head -c 时不上传', () async {
      final controller = StreamController<List<int>>();
      final writes = <List<int>>[];
      final io = BootstrapIo(input: controller.stream, write: writes.add);
      final running = AgentBootstrap(binaries: _Binaries([1])).run(
        io: io,
        sessionId: 'abcd',
        resume: false,
      );
      controller.add(
        utf8.encode('FS-PROBE Linux x86_64\nFS-NEED\n'),
      );

      await expectLater(running, throwsA(isA<AgentBootstrapException>()));
      expect(writes, isEmpty);
      await controller.close();
    });
  });
}

class _Binaries implements AgentBinaries {
  _Binaries(this.bytes);

  final List<int>? bytes;

  @override
  String get version => '0.3.9';

  @override
  Future<List<int>?> read(String platform) async => bytes;
}

Future<List<int>> _bytes(Stream<List<int>> stream) async => [
  for (final chunk in await stream.toList()) ...chunk,
];

/// 等条件成立；给「客户端正在等远端下一行」留出事件循环。
Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 2000; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('条件一直没有成立');
}