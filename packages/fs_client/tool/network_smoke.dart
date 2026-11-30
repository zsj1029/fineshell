// 在真机上验证网络页与进程详情（经协议调用 agent，而不是直接解析命令输出）。
//
//   dart run tool/network_smoke.dart <主机> <agent 路径>
//
// 覆盖：握手、net.listen（监听、连接、收发字节、属主）、process.detail（命令行、
// 工作目录、可执行文件、环境变量）。只读，不改远端任何东西。
import 'dart:convert';
import 'dart:io';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/network_smoke.dart <主机> <agent 路径>');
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

  final process = host == 'local'
      ? await Process.start(agentPath, const [])
      : await Process.start('ssh', [
          '-T',
          '-e',
          'none',
          '-o',
          'BatchMode=no',
          '-o',
          'ConnectTimeout=25',
          host,
          '--',
          agentPath,
        ]);
  // 与 test/agent_process_test.dart 的 _clientFor 保持一致：stdout 原样进，stdin 直接写。
  final client = AgentClient(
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
  process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((
    line,
  ) {
    if (_debug) stderr.write('[ssh stderr] $line');
  });

  try {
    final hello = await client.connect().timeout(const Duration(seconds: 30));
    check('握手', true, 'agent=${hello.agent}');

    // ---- 进程表（直接读 /proc）----
    final processes = await client.processes(limit: 20);
    check('process.list 有进程', processes.isNotEmpty, '${processes.length} 个');
    check(
      '进程都有命令行',
      processes.every((p) => p.command.isNotEmpty),
      processes.where((p) => p.command.isEmpty).length.toString(),
    );
    check(
      '进程都有用户名（不是 ?）',
      processes.where((p) => p.user != '?').length == processes.length,
    );
    check('内存非零（至少一个）', processes.any((p) => p.memory > 0));
    check('有可执行文件路径（至少一个）', processes.any((p) => p.executable.startsWith('/')));
    stdout.writeln('');
    stdout.writeln('进程（前 10 个，按内存）：');
    for (final p in processes.take(10)) {
      stdout.writeln(
        '  pid=${p.pid}  ${p.user}  ${p.memory}  cpu=${p.cpu.toStringAsFixed(1)}  '
        '${p.command.length > 60 ? '${p.command.substring(0, 60)}…' : p.command}  '
        '${p.executable}',
      );
    }

    // ---- 磁盘采集器（/proc/self/mounts + statvfs）----
    final collectors = await client.collectors();
    final disk = collectors.where((c) => c.name == 'disk.usage').firstOrNull;
    check(
      '有 disk.usage 采集器',
      disk != null,
      collectors.map((c) => c.name).join(', '),
    );
    check('disk.usage 在本机可用', disk?.available ?? false, disk?.reason);
    final snapshot = await client.metricsSnapshot();
    if (_debug) stderr.writeln('[debug snapshot] ${jsonEncode(snapshot)}');
    // 快照按采集器分组：`{'disk.usage': {'used_/': 42, ...}, ...}`。
    final diskSample =
        (snapshot['disk.usage'] as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    final diskKeys = diskSample.keys
        .where((k) => k.startsWith('used_'))
        .toList();
    check('磁盘指标有根分区等挂载点', diskKeys.isNotEmpty, diskKeys.take(8).join(' '));
    check(
      '磁盘使用率在 0..100',
      diskKeys.every(
        (k) => (diskSample[k] as num) >= 0 && (diskSample[k] as num) <= 100,
      ),
    );
    stdout.writeln('');
    stdout.writeln('磁盘：');
    for (final key in diskKeys.take(8)) {
      stdout.writeln('  ${key.substring(5)}  ${diskSample[key]}%');
    }

    // ---- 网络页 ----
    final net = await client.network();
    check('net.listen 无 unsupported', net.unsupported == null, net.unsupported);
    check('有监听端口', net.listeners.isNotEmpty, '${net.listeners.length} 个');
    check('监听端口都有进程名（本用户可见的）', net.listeners.any((l) => l.name != null));
    check(
      '连接的字节数不全为 0（有流量）',
      net.connections.isEmpty ||
          net.connections.any((c) => c.uploadBytes + c.downloadBytes > 0),
    );

    stdout.writeln('');
    stdout.writeln('监听（前 15 个）：');
    for (final l in net.listeners.take(15)) {
      stdout.writeln(
        '  ${l.address}:${l.port}  pid=${l.pid ?? '-'}  ${l.name ?? '-'}  '
        '连接=${l.connections}  IP=${l.remoteAddresses}  '
        '上传=${l.uploadBytes}  下载=${l.downloadBytes}',
      );
    }
    stdout.writeln('已建立的连接（前 15 条，共 ${net.connections.length}）：');
    for (final c in net.connections.take(15)) {
      stdout.writeln(
        '  ${c.localAddress}:${c.localPort} <- ${c.remoteAddress}:${c.remotePort}  '
        'pid=${c.pid ?? '-'}  ${c.name ?? '-'}  上传=${c.uploadBytes}  下载=${c.downloadBytes}',
      );
    }

    // ---- 进程详情：取第一个有 pid 的监听进程 ----
    final pid = net.listeners.map((l) => l.pid).whereType<int>().firstOrNull;
    if (pid == null) {
      check('能取到一个进程的详情', false, '没有带 pid 的监听');
    } else {
      final detail = await client.processDetail(pid);
      check('process.detail 返回的 pid 一致', detail.pid == pid);
      check('命令行非空', (detail.cmdline ?? '').isNotEmpty);
      check('可执行文件路径非空', (detail.exe ?? '').isNotEmpty);
      check('工作目录非空', (detail.cwd ?? '').isNotEmpty);
      check(
        '环境变量能读到（root）或明确说明读不到',
        detail.environ != null || detail.environUnavailable,
      );
      stdout.writeln('');
      stdout.writeln('进程 $pid 详情：');
      stdout.writeln('  命令行：${detail.cmdline}');
      stdout.writeln('  工作目录：${detail.cwd}');
      stdout.writeln('  可执行文件：${detail.exe}');
      stdout.writeln(
        '  环境变量：${detail.environ == null ? '读不到' : '${detail.environ!.length} 条'}',
      );
    }

    // ---- 不存在的进程 ----
    try {
      await client.processDetail(999999999);
      check('不存在的进程报错', false, '没有报错');
    } on Object catch (error) {
      check("不存在的进程报错", error.toString().contains("不存在"), "$error");
    }
  } finally {
    await client.close();
    process.kill();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

/// 调试输出：设 NETWORK_SMOKE_DEBUG=1 打开，打印 ssh 的标准错误。
final _debug = Platform.environment['NETWORK_SMOKE_DEBUG'] == '1';
