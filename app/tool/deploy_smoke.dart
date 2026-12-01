// 真机冒烟：自动部署 + 守护进程生命周期。
//
//   dart run tool/deploy_smoke.dart <user@host> <password>
//
// 走应用自己的 HostSession：askpass 认证 → 探测/上传 → 握手 → 终端 →
// session.end → 重新连接（第一次就要成功）→ 杀守护进程验证 FS-GONE。
//
// 会改远端 `~/.finalshell/agent/<version>/`。只在测试机上跑。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fineshell/session/host_session.dart';
import 'package:fs_client/fs_client.dart';

const _version = '0.4.5';

class _FileBinaries implements AgentBinaries {
  @override
  String get version => _version;

  @override
  Future<List<int>?> read(String platform) async {
    final name = 'fs-agent-$platform';
    for (final folder in const ['../build', 'build']) {
      final file = File('$folder/$name');
      if (file.existsSync()) return file.readAsBytes();
    }
    return null;
  }
}

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/deploy_smoke.dart <user@host> <password>');
    exit(64);
  }
  final destination = args[0];
  final password = args[1];
  final binaries = _FileBinaries();

  Future<HostSession> open(String label) async {
    final watch = Stopwatch()..start();
    final session = await HostSession.connect(
      destination,
      onPrompt: (prompt) async {
        stdout.writeln('[$label] 认证：${prompt.trim().split('\n').last}');
        return password;
      },
      binaries: binaries,
    );
    stdout.writeln(
      '[$label] 已连接 ${watch.elapsedMilliseconds}ms '
      'id=${session.sessionId} agent=${session.client.hello?.agent} '
      'home=${session.client.home}',
    );
    return session;
  }

  // ---- 1. 首次连接（缺则上传） + 文件/终端 ----
  final first = await open('首次');
  final stat = await first.client.exec(
    'ls -l "\$HOME/.finalshell/agent/$_version/fs-agent"; '
    'uname -m; echo HOME=\$HOME',
  );
  stdout.writeln('[首次] 远端 agent：\n${stat.stdout.trim()}');
  if (stat.exitCode != 0) {
    stderr.writeln('[失败] 远端没有 agent：${stat.stderr}');
    exit(1);
  }

  final terminal = await first.client.openTerminal(columns: 100, rows: 30);
  final seen = StringBuffer();
  final got = Completer<void>();
  final subscription = terminal.output.listen((data) {
    final text = utf8.decode(data, allowMalformed: true);
    seen.write(text);
    if (!got.isCompleted && seen.toString().contains('FS_SMOKE_OK')) {
      got.complete();
    }
  });
  await terminal.write('echo FS_SMOKE_OK; uname -a\r');
  await got.future.timeout(const Duration(seconds: 20));
  stdout.writeln('[终端] 收到 FS_SMOKE_OK');
  await subscription.cancel();
  await terminal.kill();

  // ---- 2. 删掉版本目录，正常关闭（session.end），验证守护进程立刻退出 ----
  final firstId = first.sessionId;
  await first.client.exec('rm -rf "\$HOME/.finalshell/agent/$_version"');
  await first.dispose();
  await Future<void>.delayed(const Duration(seconds: 2));

  // ---- 3. 重新连接：第一次就该成功（新 id、新会话），并重新上传 ----
  final second = await open('重开');
  final processes = await second.client.exec(
    "ps -eo pid,args | grep '[f]s-agent' || true",
  );
  stdout.writeln('[重开] 远端 fs-agent：\n${processes.stdout.trim()}');
  if (processes.stdout.contains(firstId)) {
    stderr.writeln('[失败] 旧会话 $firstId 没有退出');
    exit(1);
  }
  final uploaded = await second.client.exec(
    'test -x "\$HOME/.finalshell/agent/$_version/fs-agent" && echo REUPLOADED',
  );
  if (!uploaded.stdout.contains('REUPLOADED')) {
    stderr.writeln('[失败] 重开时没有重新上传 agent');
    exit(1);
  }
  stdout.writeln('[重开] 旧会话已退出，agent 已重新上传');

  // 守护进程日志放到“重开”之后检查：这时刚重传了当前构建，
  // 才能确认新二进制真的在写日志（已有旧构建时首连不会上传）。
  await Future<void>.delayed(const Duration(milliseconds: 300));
  final log = await second.client.exec(
    'tail -3 "\$HOME/.finalshell/run/${second.sessionId}.log" 2>/dev/null || true',
  );
  stdout.writeln('[重开] 守护进程日志：\n${log.stdout.trim()}');
  if (!log.stdout.contains('daemon ${second.sessionId}')) {
    stderr.writeln('[失败] 守护进程日志没有写出来');
    exit(1);
  }

  // ---- 4. 杀掉自己的守护进程，验证 --resume 收到 FS-GONE 后停止重拨 ----
  final third = second;
  final thirdId = third.sessionId;
  final daemon = await third.client.exec(
    "ps -eo pid,args | grep -- '--daemon $thirdId' | grep -v grep || true",
  );
  stdout.writeln('[FS-GONE] 守护进程：${daemon.stdout.trim()}');
  if (daemon.stdout.trim().isEmpty) {
    stderr.writeln('[失败] 没找到守护进程');
    exit(1);
  }

  // 用另一条连接杀，避免 exec 答复随守护进程一起消失。
  final killer = await open('杀手');
  final killed = await killer.client.exec(
    "pkill -9 -f -- '--daemon $thirdId' || true",
  );
  stdout.writeln('[FS-GONE] kill：${killed.stdout.trim()}');
  await killer.dispose();

  final deadline = DateTime.now().add(const Duration(seconds: 40));
  while (DateTime.now().isBefore(deadline)) {
    if (!third.reconnecting && third.error == '远端会话已结束，请重新连接') {
      break;
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  if (third.error != '远端会话已结束，请重新连接') {
    stderr.writeln(
      '[失败] 会话结束后状态不对：error=${third.error} '
      'reconnecting=${third.reconnecting}',
    );
    exit(1);
  }
  stdout.writeln('[FS-GONE] 客户端已停止重拨，提示重新连接');
  await third.dispose();

  stdout.writeln('全部通过');
  exit(0);
}