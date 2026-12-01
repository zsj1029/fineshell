import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fineshell/session/agent_binaries.dart';
import 'package:fineshell/session/host_session.dart';
import 'package:flutter_test/flutter_test.dart';

/// 本地终端的第一道门槛：打包在资源里的本机 agent 必须能落盘、运行，
/// 并且能走完整的会话/终端链路。
///
/// 用普通 `test` 而不是 `testWidgets`：后者是 fake-async 环境，真实文件
/// I/O 和 `Process.run` 会一直挂着；这里只需要 Flutter binding 来读
/// rootBundle 里的资源。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('打包的本机 agent 能落盘、运行并开出本地终端', () async {
    final platform = AssetAgentBinaries.localPlatform();
    // 没有该平台构建的机器（比如 macOS）跳过。
    if (!const {'windows-x64', 'linux-x64', 'linux-arm64'}.contains(platform)) {
      return;
    }

    final temp = await Directory.systemTemp.createTemp('fs_local_agent_');
    addTearDown(() async {
      if (temp.existsSync()) await temp.delete(recursive: true);
    });

    final path = await const AssetAgentBinaries().ensureLocalAgent(
      directory: temp,
    );
    expect(File(path).existsSync(), isTrue);
    expect(await File(path).length(), greaterThan(1 << 20));

    final version = await Process.run(path, ['--version']);
    expect(version.exitCode, 0);
    expect(version.stdout, contains('fs-agent 0.4.5'));

    // 和应用里“本地终端”按钮走同一条路。
    final session = await HostSession.connectLocal(agentExecutable: path);
    try {
      expect(session.client.hello?.host.paths, isNotEmpty);
      final terminal = await session.client.openTerminal(columns: 80, rows: 24);
      final seen = StringBuffer();
      final got = Completer<void>();
      final subscription = terminal.output.listen((data) {
        seen.write(utf8.decode(data, allowMalformed: true));
        if (!got.isCompleted && seen.toString().contains('LOCAL_OK')) {
          got.complete();
        }
      });
      await terminal.write('echo LOCAL_OK\r');
      await got.future.timeout(const Duration(seconds: 15));
      await subscription.cancel();
      await terminal.kill();
    } finally {
      await session.dispose();
    }
  });
}
