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
      // 第一次取表没有基线：速率必须全是 0，而不是把累计字节当成速率。
      '第一次取表没有基线，速率全为 0',
      net.listeners.every((l) => l.uploadRate == 0 && l.downloadRate == 0) &&
          net.connections.every((c) => c.uploadRate == 0 && c.downloadRate == 0),
    );

    stdout.writeln('');
    stdout.writeln('监听（前 15 个）：');
    for (final l in net.listeners.take(15)) {
      stdout.writeln(
        '  ${l.address}:${l.port}  pid=${l.pid ?? '-'}  ${l.name ?? '-'}  '
        '连接=${l.connections}  IP=${l.remoteAddresses}  '
        '上传=${l.uploadRate}B/s  下载=${l.downloadRate}B/s',
      );
    }
    stdout.writeln('已建立的连接（前 15 条，共 ${net.connections.length}）：');
    for (final c in net.connections.take(15)) {
      stdout.writeln(
        '  ${c.localAddress}:${c.localPort} <- ${c.remoteAddress}:${c.remotePort}  '
        'pid=${c.pid ?? '-'}  ${c.name ?? '-'}  上传=${c.uploadRate}B/s  下载=${c.downloadRate}B/s',
      );
    }

    // ---- 速率是「当前」，不是累计 ----
    //
    // 判据：有流量时速率非零；流量停了之后，同一个监听的速率要掉下来。
    // 如果实现成累计字节，停下来以后数字只会保持或继续变大，不会下降。
    final sshdBefore = _sshdRate(net);
    {
      // 走本机 ssh 连接吐 2 MB：这条连接就是 sshd 上的一个连接。
      await client.exec('head -c 2000000 /dev/zero | tr "\\0" a');
      final busy = await client.network();
      final busyRate = _sshdRate(busy);
      check(
        '有流量时 sshd 监听的速率非零',
        busyRate != null && busyRate > 0,
        'rate=$busyRate',
      );

      await Future<void>.delayed(const Duration(seconds: 6));
      final idle = await client.network();
      final idleRate = _sshdRate(idle);
      check(
        '流量停止后速率回落（不是累计值）',
        idleRate != null && busyRate != null && idleRate < busyRate ~/ 4,
        'busy=$busyRate idle=$idleRate before=$sshdBefore',
      );
      stdout.writeln(
        '  速率：空闲前=${sshdBefore ?? '-'}B/s  传输中=${busyRate ?? '-'}B/s  '
        '停止后=${idleRate ?? '-'}B/s',
      );
    }

    // ---- 入站 / 出站 ----
    //
    // 出站连接要靠 pid 归到监听上，而「进程 A 连出去」只有 A 自己也是监听
    // 进程时才看得见（FinalShell 里就是同一个进程既监听又连出去，比如
    // trojan-rust：本地 1443 收连接，同时连 Cloudflare:443）。
    //
    // socat 的 `fork` 会把连接交给子进程，父进程只听，造不出这种形态；
    // 这里用 perl 在一个进程里建两个 socket，并且持续有流量：
    // 探针监听 18090，同时自己连到 18090 并不断写数据（对端是它自己的
    // 监听，内核会把数据收进 accept 队列，不需要额外读）。
    // 这样「出站」页签既要有条目，速率也必须非 0。
    final outboundTerminal = await client.openTerminal(columns: 80, rows: 24);
    try {
      await outboundTerminal.write(
        'perl -MIO::Socket::INET -e \''
        // 探针：监听 18090，同时自己连出到 18090 并持续写 64 KiB/轮。
        '\$l=IO::Socket::INET->new(Listen=>5,LocalPort=>18090,ReuseAddr=>1,'
        'Proto=>"tcp") or die \$!;'
        '\$o=IO::Socket::INET->new(PeerAddr=>"127.0.0.1",PeerPort=>18090,'
        'Proto=>"tcp") or die \$!;'
        // accept 出来读走，避免 TCP 窗口塞满后写入阻塞。
        '\$i=\$l->accept() or die \$!;'
        '\$p="x" x 65536;'
        'for (1..80) { syswrite(\$o,\$p); my \$b; sysread(\$i,\$b,65536);'
        ' select(undef,undef,undef,0.2); }\' &\r',
      );
      // 给第一轮采样留时间，再取表：第二次才有基线。
      await Future<void>.delayed(const Duration(seconds: 3));
      final withOutbound = await client.network();
      await Future<void>.delayed(const Duration(seconds: 3));
      final second = await client.network();

      final outbound = [
        for (final c in second.connections)
          if (c.direction == NetDirection.outbound) c,
      ];
      check('有出站连接', outbound.isNotEmpty, '${outbound.length} 条');

      // 找到「自己监听 18090、又连出去」的那个进程。
      final selfListen = withOutbound.listeners
          .where((l) => l.port == 18090 && l.pid != null)
          .toList();
      check('单进程监听的端口解析出了 pid', selfListen.isNotEmpty);
      final pid = selfListen.isEmpty ? null : selfListen.first.pid;
      final own = [
        for (final c in outbound)
          if (pid != null && c.pid == pid) c,
      ];
      check(
        '同一进程的出站连接解析出了属主',
        own.isNotEmpty,
        'outbound=${outbound.map((c) => '${c.localPort}->${c.remotePort}:${c.pid}').join(' ')}',
      );
      check(
        '出站连接的属主同时也是监听进程（界面能挂到监听下面）',
        own.isNotEmpty,
        'pid=$pid',
      );
      // 关键：出站连接也必须算出速率（回归：「出站永远是 0」）。
      check(
        '出站连接有非零速率',
        own.any((c) => c.uploadRate + c.downloadRate > 0),
        own.map((c) => '${c.localPort}:${c.uploadRate}+${c.downloadRate}').join(' '),
      );

      stdout.writeln('');
      stdout.writeln('出站连接（前 10 条）：');
      for (final c in outbound.take(10)) {
        stdout.writeln(
          '  ${c.localAddress}:${c.localPort} -> '
          '${c.remoteAddress}:${c.remotePort}  pid=${c.pid ?? '-'}  '
          '上传=${c.uploadRate}B/s  下载=${c.downloadRate}B/s',
        );
      }
      await outboundTerminal.write('pkill -f "LocalPort=>18090" || true\r');
    } finally {
      await outboundTerminal.kill();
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

/// 监听 22 端口（sshd）当前的下载速率合计（B/s）；找不到返回 null。
int? _sshdRate(NetSnapshot snapshot) {
  final sshd = [
    for (final l in snapshot.listeners)
      if (l.port == 22) l,
  ];
  if (sshd.isEmpty) return null;
  return sshd.fold<int>(0, (sum, l) => sum + l.downloadRate);
}

/// 调试输出：设 NETWORK_SMOKE_DEBUG=1 打开，打印 ssh 的标准错误。
final _debug = Platform.environment['NETWORK_SMOKE_DEBUG'] == '1';
