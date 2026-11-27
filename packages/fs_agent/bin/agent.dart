// FinalShell agent：跑在远端主机上的无界面程序，通过 stdin/stdout 服务客户端。
//
//   fs-agent                       在 stdin/stdout 上服务（一次性会话）
//   fs-agent --session <id>        接到一个可续传的会话（断线重连）
//   fs-agent --daemon <id>         常驻会话本体（自动由 --session 拉起）
//   fs-agent --self-test           在本机验证伪终端实现
//   fs-agent --version / --help
//
// 规矩：**stdout 只放协议字节**。日志一律走 stderr——把文字混进 stdout
// 会让对端把日志当成协议行（虽然行协议会忽略不认识的行，但白费带宽，
// 也会让调试时看不出问题）。
import 'dart:async';
import 'dart:io';

import 'package:fs_agent/fs_agent.dart';
import 'package:fs_protocol/fs_protocol.dart';

const _usage = '''
用法：fs-agent [选项]

  (无参数)                 在 stdin/stdout 上服务客户端
  --session <id>           接上一个可续传的会话（断线后重连接回）
  --daemon <id>            常驻会话本体（由 --session 自动拉起，不手动用）
  --version                打印版本后退出
  --self-test              在本机验证伪终端实现（起真实进程）
  --help                   显示这段说明

会话相关（配合 --session / --daemon）：
  --grace <秒>             断线后会话最多保留多久（默认 10800 = 3 小时）
  --heartbeat <毫秒>       心跳间隔（默认 5000）
  --run <目录>             运行目录（放 socket 与日志，默认 ~/.finalshell/run）
''';

const _version = '0.1.0';

void _log(String line) {
  try {
    stderr.writeln('[fs-agent] $line');
  } on Object {
    // 连 stderr 都写不了就不用管了。
  }
}

Future<void> main(List<String> args) async {
  if (args.contains('--help') || args.contains('-h')) {
    stdout.write(_usage);
    return;
  }
  if (args.contains('--version') || args.contains('-V')) {
    stdout.writeln('fs-agent $_version');
    return;
  }
  if (args.contains('--self-test')) {
    exitCode = await runSelfTest();
    await stdout.flush();
    exit(exitCode);
  }

  // 对端断开后往 stdout 写会抛「管道正在被关闭」，而且是**异步**抛的。
  // 用一个 zone 接住：任何未捕获的异步错误都当作断开处理。
  await runZonedGuarded(
    () => _main(args),
    (error, stack) {
      _log('uncaught: $error');
      exit(0);
    },
  );
}

Future<void> _main(List<String> args) async {
  final session = Session.fromArguments(args, _home());

  // 守护进程模式要求 unix socket。Windows 上没有，直接退回一次性模式
  // ——否则会去起一个永远连不上的 bridge，整个 agent 变得不可用。
  if (session != null && !Session.supported) {
    _log('本平台不支持会话守护进程，改为一次性会话');
    await _serveOnce();
    return;
  }

  if (session != null && args.contains('--daemon')) {
    await _runDaemon(session, args);
    return;
  }
  if (session != null && args.contains('--session')) {
    await _runSession(session, args);
    return;
  }
  await _serveOnce();
}

/// 一次性会话：连接本身就是会话，断了就没了。
///
/// 没有 `--session` 时的行为，也是不支持守护进程的平台（Windows）上唯一
/// 能用的模式。
Future<void> _serveOnce() async {
  final host = AgentHost(
    link: ChannelLink(
      input: stdin,
      write: (bytes) {
        try {
          stdout.add(bytes);
        } on Object {
          // 对端没了。
        }
      },
      close: () {},
    ),
  );

  _watchHangups(() => unawaited(host.shutdown()));
  await host.peer.done;
  await host.shutdown();
  await _flush();
}

/// 会话模式：把 stdin/stdout 接到远端会话的 socket 上。
Future<void> _runSession(Session session, List<String> args) async {
  final resume = await _hasDaemon(session);
  final code = await session.runBridge(
    resume: resume,
    daemon: () => session.startDaemon(_sessionPassThrough(args)),
  );
  await _flush();
  exit(code);
}

/// 守护进程：真正持有会话的那个进程。
Future<void> _runDaemon(Session session, List<String> args) async {
  _log('daemon ${session.id} starting');
  final endedNormally = await session.runDaemon(
    log: _log,
    serve: (lines, send) {
      // 用 runDaemon 建好的那条通道：它才是接在 socket 上的。
      // 早先这里又 new 了一个 ResumableChannel，消息进了死队列，
      // 握手永远不完成——守护进程起来了、socket 也在，就是没反应。
      final peer = RpcPeer(lines, send);
      final agent = AgentSession(peer: peer, agentVersion: _version);
      unawaited(peer.done.then((_) => agent.shutdown()));
      return peer;
    },
  );
  _log('daemon ${session.id} ended (${endedNormally ? 'normal' : 'abnormal'})');
  await _flush();
  exit(0);
}

Future<bool> _hasDaemon(Session session) async {
  // 有没有现成的 socket 由 runBridge 自己判断；这里只问「这是第一次吗」。
  return false;
}

/// 传给守护进程的参数：去掉 `--session`，其余（--run、--grace 等）保留。
List<String> _sessionPassThrough(List<String> args) {
  final result = <String>[];
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--session') {
      i++; // 跳过它的值
      continue;
    }
    result.add(args[i]);
  }
  return result;
}

void _watchHangups(void Function() onGone) {
  if (Platform.isWindows) return;
  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    try {
      signal.watch().listen((_) => onGone());
    } on Object catch (error) {
      _log('cannot watch $signal: $error');
    }
  }
}

Future<void> _flush() async {
  try {
    await stdout.flush();
  } on Object {
    // 对端已经走了。
  }
}

String _home() {
  final environment = Platform.environment;
  return Platform.isWindows
      ? (environment['USERPROFILE'] ?? Directory.current.path)
      : (environment['HOME'] ?? Directory.current.path);
}
