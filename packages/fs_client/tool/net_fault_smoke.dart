// 断线测试：模拟**真实**会发生的网络故障。
//
//   dart run tool/net_fault_smoke.dart <主机> <agent 路径>
//
// ## 为什么不再「随机丢字节」
//
// 第一版在 ssh 的字节流中间随机删字节。那是个**不存在的故障模式**：
// ssh 跑在 TCP 上，TCP 自己负责重传与重排，进程从 stdout 读到的永远是
// 完整有序的流。BBR 之类只影响吞吐与延迟，不影响「会不会缺字节」。
// 按那个模型测出来的「请求超时」是假问题。
//
// ## 真实会坏的是什么
//
// 整个 TCP 连接死掉：Wi-Fi 切换、合盖、NAT 表项超时、运营商掐长连接。
// 这时 ssh 进程退出、字节流出 EOF，TCP 救不了。这一层才是应用要管的。
//
// 所以这里的故障是：
//
//   1. 正常跑一轮，记录基线；
//   2. 中途杀掉 ssh 进程（等价于网线被拔），看客户端能不能发现；
//   3. 看断线时未完成的请求是否以明确错误收尾，而不是永久挂着。
//
// 注意：**现在断线就等于会话丢失**——agent 读到 stdin EOF 就退出，远端
// 的终端跟着死。要跨断线保住会话，需要「守护进程 + 重连接回」，
// 那是下一步的工作，见 docs/agent-architecture.md。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/net_fault_smoke.dart <主机> <agent 路径>');
    exit(64);
  }
  final host = args[0];
  final agentPath = args[1];

  var failures = 0;
  void check(String name, bool ok, [String? detail]) {
    stdout.writeln(
      '  ${ok ? 'ok  ' : 'FAIL'}  $name${ok || detail == null ? '' : ' — $detail'}',
    );
    if (!ok) failures++;
  }

  stdout.writeln('断线测试：$host\n');

  // ---- 1. 基线 ----
  stdout.writeln('--- 基线 ---');
  final baseline = await _open(host, agentPath);
  if (baseline == null) {
    check('建立连接', false);
    exit(1);
  }
  final (client, ssh) = baseline;
  try {
    await client.connect().timeout(const Duration(seconds: 40));
    check('握手', true);

    final result = await client.exec('echo baseline-ok');
    check('exec', result.stdout.contains('baseline-ok'));

    final home = client.home ?? '/tmp';
    final paths = client.paths;
    final file = paths.join(home, '.fs-baseline.bin');
    final payload = Uint8List.fromList(List.generate(64 * 1024, (i) => i & 0xFF));
    await client.write(file, payload);
    check('64 KB 文件往返', _same(await client.read(file), payload));
    await client.delete(file);

    // 终端输出完整（这条靠 TCP，不该出问题；出问题说明实现有 bug）。
    final terminal = await client.openTerminal(columns: 100, rows: 30);
    final output = StringBuffer();
    terminal.output
        .map((b) => utf8.decode(b, allowMalformed: true))
        .listen(
          output.write,
          onError: (Object error) => stdout.writeln('     终端流结束：$error'),
        );
    await terminal.write('for i in 1 2 3 4 5; do echo LINE-\$i; done\r');
    final gotAll = await _until(
      () => output.toString().contains('LINE-5'),
      timeout: const Duration(seconds: 30),
    );
    final text = output.toString();
    check(
      '终端输出完整有序',
      gotAll && text.indexOf('LINE-1') < text.indexOf('LINE-5'),
    );
  } on Object catch (error) {
    check('基线', false, '$error');
  } finally {
    await client.close();
    ssh.kill();
  }

  // ---- 2. 连接中途被切断 ----
  stdout.writeln('\n--- 中途杀掉 ssh（等价于拔网线）---');
  final cut = await _open(host, agentPath);
  if (cut == null) {
    check('建立连接', false);
    exit(1);
  }
  final (cutClient, cutSsh) = cut;
  try {
    await cutClient.connect().timeout(const Duration(seconds: 40));
    check('握手', true);

    // 发一个不会马上返回的请求，然后在它返回之前杀掉 ssh。
    stdout.writeln('     发出一条慢命令后立即切断连接…');
    final pending = cutClient.exec('sleep 30 && echo never');
    final observed = pending.then<Object>(
      (value) => value,
      onError: (Object error) => error,
    );

    await Future<void>.delayed(const Duration(milliseconds: 300));
    cutSsh.kill(ProcessSignal.sigkill);

    // 未完成的请求必须**以明确错误收尾**，而不是永久挂着。
    // 注意：链路会先被 detect 到断（stdin EOF / 进程退出），
    // RpcPeer 的超时（30 秒）是兜底，不该是唯一的出口。
    final outcome = await observed.timeout(
      const Duration(seconds: 25),
      onTimeout: () => 'timeout',
    );
    check(
      '未完成的请求以错误收尾，没有永久挂着',
      outcome != 'timeout',
      outcome is RpcError
          ? '错误码 ${outcome.code}：${outcome.message}'
          : '$outcome',
    );

    if (outcome is RpcError) {
      check(
        '错误类型可辨认（disconnected）',
        outcome.code == RpcError.disconnected,
        '实际错误码 ${outcome.code}',
      );
    }

    check('断线后 client 报告已断开', cutClient.closed);
  } on Object catch (error) {
    check('断线场景', false, '$error');
  } finally {
    await cutClient.close();
    cutSsh.kill();
  }

  // ---- 3. 重连后是全新会话 ----
  stdout.writeln('\n--- 重连（当前实现是全新会话）---');
  final again = await _open(host, agentPath);
  if (again == null) {
    check('重连', false);
  } else {
    final (againClient, againSsh) = again;
    try {
      await againClient.connect().timeout(const Duration(seconds: 40));
      final result = await againClient.exec('echo reconnected');
      check('重连后能用', result.stdout.contains('reconnected'));
      stdout.writeln(
        '     注意：远端会话没有保住——断线时 agent 读到 EOF 就退出了。',
      );
    } on Object catch (error) {
      check('重连后能用', false, '$error');
    } finally {
      await againClient.close();
      againSsh.kill();
    }
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

Future<(AgentClient, Process)?> _open(String host, String agentPath) async {
  try {
    final ssh = await Process.start('ssh', [
      '-T',
      '-e',
      'none',
      '-o',
      'BatchMode=no',
      '-o',
      'ServerAliveInterval=15',
      '-o',
      'ServerAliveCountMax=3',
      '-o',
      'ConnectTimeout=25',
      host,
      '--',
      agentPath,
    ]);
    final client = _clientFor(ssh);
    
    ssh.stderr.transform(utf8.decoder).listen((_) {});
    // ssh 进程退出（连接断了）→ 让协议栈也知道。
    ssh.exitCode.then((code) {
      client.peer.close();
    }, onError: (_) {});
    return (client, ssh);
  } on Object catch (error) {
    stderr.writeln('起 ssh 失败：$error');
    return null;
  }
}

Future<bool> _until(
  bool Function() predicate, {
  required Duration timeout,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  return true;
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// 把一个子进程当作传输：stdout 进、stdin 出。
AgentClient _clientFor(Process process) => AgentClient(
  ChannelLink(
    input: process.stdout.cast<List<int>>(),
    write: (bytes) {
      try {
        process.stdin.add(bytes);
      } on Object {
        // 管道已关。
      }
    },
    close: () => process.kill(),
  ),
);
