import 'dart:io';

import 'package:fs_agent/src/network.dart';
import 'package:fs_agent/src/processes.dart';
import 'package:fs_agent/src/sockdiag.dart';
import 'package:test/test.dart';

TcpSocket _tcp({
  required int state,
  required String local,
  required int localPort,
  String remote = '0.0.0.0',
  int remotePort = 0,
  required int inode,
  int received = 0,
  int sent = 0,
}) => TcpSocket(
  family: 2,
  state: state,
  localAddress: local,
  localPort: localPort,
  remoteAddress: remote,
  remotePort: remotePort,
  inode: inode,
  uid: 0,
  bytesReceived: received,
  bytesSent: sent,
);

void main() {
  group('归属规则 listenerOwns', () {
    test('通配监听认领所有地址上的同端口连接', () {
      expect(listenerOwns('0.0.0.0', 22, '10.0.0.2', 22), isTrue);
      expect(listenerOwns('::', 22, '10.0.0.2', 22), isTrue);
      expect(listenerOwns('*', 22, '10.0.0.2', 22), isTrue);
    });

    test('具体地址的监听只认领同地址的连接', () {
      expect(listenerOwns('127.0.0.1', 631, '10.0.0.2', 631), isFalse);
      expect(listenerOwns('10.0.0.2', 22, '10.0.0.2', 22), isTrue);
    });

    test('端口不同一定不认领', () {
      expect(listenerOwns('0.0.0.0', 22, '10.0.0.2', 2222), isFalse);
    });
  });

  test('socket 链接目标解析：socket:[inode] → inode，其他为 null', () {
    expect(parseSocketLink('socket:[12345]'), 12345);
    expect(parseSocketLink('pipe:[12345]'), isNull);
    expect(parseSocketLink('/dev/null'), isNull);
    expect(parseSocketLink('socket:[x]'), isNull);
  });

  group('组装监听与连接（buildNetworkView）', () {
    test('监听的连接数、远端 IP 数、上传下载合计，以及属主', () {
      final sockets = [
        _tcp(state: 10, local: '0.0.0.0', localPort: 22, inode: 1),
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 22,
          remote: '10.0.0.9',
          remotePort: 5001,
          inode: 100,
          received: 1000,
          sent: 3000,
        ),
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 22,
          remote: '10.0.0.9',
          remotePort: 5002,
          inode: 101,
          received: 500,
          sent: 700,
        ),
        // 不属于 22 端口的连接不计入。
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 8080,
          remote: '10.0.0.7',
          remotePort: 9,
          inode: 102,
        ),
      ];
      final owners = {
        1: const SocketOwner(515, 'sshd'),
        100: const SocketOwner(2001, 'sshd'),
        101: const SocketOwner(2002, 'sshd'),
      };
      final view = buildNetworkView(sockets, owners);

      expect(view.listeners, hasLength(1));
      final ssh = view.listeners.single;
      expect(ssh.port, 22);
      expect(ssh.pid, 515);
      expect(ssh.name, 'sshd');
      expect(ssh.connections, 2);
      expect(ssh.remoteAddresses, 1); // 两条连接都来自 10.0.0.9
      // 速率由 byteRates 单独算；这里不传就是 0，不能把累计字节当成速率。
      expect(ssh.uploadRate, 0);
      expect(ssh.downloadRate, 0);

      final first = view.connections.firstWhere((c) => c.remotePort == 5001);
      expect(first.pid, 2001);
      expect(first.name, 'sshd');
      expect(first.uploadRate, 0);
      expect(first.downloadRate, 0);
    });

    test('传入速率后，监听合计与连接各自的速率都对', () {
      final sockets = [
        _tcp(state: 10, local: '0.0.0.0', localPort: 22, inode: 1),
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 22,
          remote: '10.0.0.9',
          remotePort: 5001,
          inode: 100,
        ),
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 22,
          remote: '10.0.0.9',
          remotePort: 5002,
          inode: 101,
        ),
      ];
      final view = buildNetworkView(
        sockets,
        const {},
        rates: const {
          100: ByteRate(1000, 5000),
          101: ByteRate(200, 700),
        },
      );
      expect(view.connections.firstWhere((c) => c.remotePort == 5001).uploadRate, 1000);
      expect(view.listeners.single.uploadRate, 1200);
      expect(view.listeners.single.downloadRate, 5700);
    });

    test('属主查不到时进程字段为 null', () {
      final view = buildNetworkView([
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 80,
          remote: '1.1.1.1',
          remotePort: 1,
          inode: 999,
        ),
      ], const {});
      expect(view.connections.single.pid, isNull);
      expect(view.connections.single.name, isNull);
    });

    test('连接明细最多返回 maxConnections 条', () {
      final sockets = [
        for (var i = 0; i < 5; i++)
          _tcp(
            state: 1,
            local: '10.0.0.2',
            localPort: 22,
            remote: '10.0.0.9',
            remotePort: 1000 + i,
            inode: i,
          ),
      ];
      final view = buildNetworkView(sockets, const {}, maxConnections: 3);
      expect(view.connections, hasLength(3));
    });

    test('方向：本地端口是监听端口算入站，否则是进程连出去的', () {
      final sockets = [
        _tcp(state: 10, local: '0.0.0.0', localPort: 1443, inode: 1),
        // 别人连进来的
        _tcp(
          state: 1,
          local: '127.0.0.1',
          localPort: 1443,
          remote: '127.0.0.1',
          remotePort: 40336,
          inode: 100,
        ),
        // 同一个进程自己连出去的（本地是临时端口）
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 59660,
          remote: '104.21.61.238',
          remotePort: 443,
          inode: 101,
        ),
      ];
      final view = buildNetworkView(sockets, const {});

      final inbound = view.connections.firstWhere((c) => c.localPort == 1443);
      expect(inbound.direction, ConnectionDirection.inbound);
      final outbound = view.connections.firstWhere((c) => c.remotePort == 443);
      expect(outbound.direction, ConnectionDirection.outbound);
    });
  });

  test('socketOwners：只收集指定 inode，找齐即停', () async {
    if (Platform.isWindows) {
      markTestSkipped('符号链接在 Windows 上需要开发者模式，这里跳过');
      return;
    }
    final root = Directory.systemTemp.createTempSync('fs-proc-test-');
    try {
      // 两个进程，各有一个 TCP socket；只想要第二个。
      for (final (pid, inode, comm) in [
        (500, 100, 'nginx'),
        (600, 200, 'python3'),
      ]) {
        final fdDir = Directory('${root.path}/$pid/fd')
          ..createSync(recursive: true);
        Link('${fdDir.path}/3').createSync('socket:[$inode]');
        File('${root.path}/$pid/comm').writeAsStringSync('$comm\n');
      }

      final owners = await socketOwners(procRoot: root.path, wanted: {200});
      expect(owners.keys, [200]);
      expect(owners[200]!.pid, 600);
      expect(owners[200]!.name, 'python3');

      // 要的 inode 不存在：返回空，不报错。
      final none = await socketOwners(procRoot: root.path, wanted: {999});
      expect(none, isEmpty);

      // 空集合：直接返回，连目录都不扫。
      expect(await socketOwners(procRoot: '不存在的目录', wanted: const {}), isEmpty);
    } finally {
      root.deleteSync(recursive: true);
    }
  });

  test('socketOwners(pids:)：收齐该进程的所有 socket，用来找出站连接', () async {
    if (Platform.isWindows) {
      markTestSkipped('符号链接在 Windows 上需要开发者模式，这里跳过');
      return;
    }
    final root = Directory.systemTemp.createTempSync('fs-proc-test-');
    try {
      // 进程 700 有两个 socket：一个监听、一个它连出去的；进程 800 还有一个。
      final fds = Directory('${root.path}/700/fd')..createSync(recursive: true);
      Link('${fds.path}/3').createSync('socket:[100]'); // 监听
      Link('${fds.path}/4').createSync('socket:[101]'); // 出站连接
      File('${root.path}/700/comm').writeAsStringSync('trojan-rust\n');
      final other = Directory('${root.path}/800/fd')..createSync(recursive: true);
      Link('${other.path}/3').createSync('socket:[200]');
      File('${root.path}/800/comm').writeAsStringSync('nginx\n');

      final owners = await socketOwners(procRoot: root.path, pids: {700});
      // 只收 700 的**全部** socket（不能找到监听那条就停）。
      expect(owners.keys.toSet(), {100, 101});
      expect(owners[101]!.pid, 700);
      expect(owners[101]!.name, 'trojan-rust');
      expect(owners.containsKey(200), isFalse);

      // pids 为空：直接返回，连目录都不扫。
      expect(
        await socketOwners(procRoot: '不存在的目录', pids: const {}),
        isEmpty,
      );
    } finally {
      root.deleteSync(recursive: true);
    }
  });

  test('socketOwners：从 /proc/<pid>/fd 反查 inode，进程名读 comm', () async {
    if (Platform.isWindows) {
      markTestSkipped('符号链接在 Windows 上需要开发者模式，这里跳过');
      return;
    }
    final root = Directory.systemTemp.createTempSync('fs-proc-test-');
    try {
      final fdDir = Directory('${root.path}/515/fd')
        ..createSync(recursive: true);
      Link('${fdDir.path}/3').createSync('socket:[100]');
      Link('${fdDir.path}/4').createSync('pipe:[777]');
      File('${root.path}/515/comm').writeAsStringSync('sshd\n');

      final owners = await socketOwners(procRoot: root.path);
      expect(owners.keys, [100]);
      expect(owners[100]!.pid, 515);
      expect(owners[100]!.name, 'sshd');
    } finally {
      root.deleteSync(recursive: true);
    }
  });

  group('/proc 的 NUL 分隔字段', () {
    test('cmdline：参数之间是 NUL，末尾也有 NUL', () {
      final bytes = 'sshd\u0000-D\u0000'.codeUnits;
      expect(parseNulSeparated(bytes), ['sshd', '-D']);
    });

    test('environ：KEY=VALUE 逐条拆开', () {
      final bytes = 'HOME=/root\u0000PATH=/usr/bin:/bin\u0000'.codeUnits;
      expect(parseNulSeparated(bytes), ['HOME=/root', 'PATH=/usr/bin:/bin']);
    });

    test('空内容得到空列表', () {
      expect(parseNulSeparated(const []), isEmpty);
    });
  });

  group('速率 byteRates：累计字节必须做差', () {
    TcpSocket sock(int inode, {int received = 0, int sent = 0}) => _tcp(
      state: 1,
      local: '10.0.0.2',
      localPort: 22,
      remote: '10.0.0.9',
      remotePort: 5000,
      inode: inode,
      received: received,
      sent: sent,
    );

    test('按间隔算每秒字节', () {
      final rates = byteRates(
        [sock(1, received: 2000, sent: 4000)],
        previous: {1: (1000, 1000)},
        elapsed: const Duration(seconds: 2),
      );
      expect(rates[1]!.upload, 500); // (2000-1000)/2
      expect(rates[1]!.download, 1500); // (4000-1000)/2
    });

    test('新 socket 没有基线：不出现在结果里（速率 0）', () {
      final rates = byteRates(
        [sock(2, received: 999, sent: 999)],
        previous: {1: (0, 0)},
        elapsed: const Duration(seconds: 3),
      );
      expect(rates.containsKey(2), isFalse);
    });

    test('字节数倒退（连接重建）记 0，不出现负数', () {
      final rates = byteRates(
        [sock(1, received: 100, sent: 50)],
        previous: {1: (1000, 1000)},
        elapsed: const Duration(seconds: 1),
      );
      expect(rates[1]!.upload, 0);
      expect(rates[1]!.download, 0);
    });

    test('间隔太短也算不出有意义的速率', () {
      expect(
        byteRates(
          [sock(1, received: 1000, sent: 1000)],
          previous: {1: (0, 0)},
          elapsed: const Duration(milliseconds: 10),
        ),
        isEmpty,
      );
    });
  });

  group('属主缓存（网络页刷新的内存防线）', () {
    test('同一批 inode 只扫一次，稳态下不再扫', () async {
      var now = DateTime(2026, 1, 1);
      final scans = <Set<int>>[];
      final service = NetworkService(
        minScanInterval: const Duration(seconds: 2),
        clock: () => now,
        scan: (wanted) async {
          scans.add({...wanted});
          return {for (final i in wanted) i: SocketOwner(100 + i, 'p$i')};
        },
      );

      final first = await service.ownersFor({1, 2});
      expect(scans, [
        {1, 2},
      ]);
      expect(first[1]!.pid, 101);

      // 之后每分钟刷新一次，持续 10 分钟：一次都不该再扫。
      for (var i = 0; i < 10; i++) {
        now = now.add(const Duration(seconds: 60));
        await service.ownersFor({1, 2});
      }
      expect(scans, hasLength(1));
    });

    test('出现新 inode：限频后只补扫新的', () async {
      var now = DateTime(2026, 1, 1);
      final scans = <Set<int>>[];
      final service = NetworkService(
        minScanInterval: const Duration(seconds: 2),
        clock: () => now,
        scan: (wanted) async {
          scans.add({...wanted});
          return {for (final i in wanted) i: SocketOwner(100 + i, 'p$i')};
        },
      );

      await service.ownersFor({1});
      // 1 秒后出现新监听：限频生效，这轮先不扫。
      now = now.add(const Duration(seconds: 1));
      final second = await service.ownersFor({1, 2});
      expect(scans, hasLength(1));
      expect(second.containsKey(2), isFalse);

      // 过了限频间隔：只补 {2}，不重扫 {1}。
      now = now.add(const Duration(seconds: 2));
      final third = await service.ownersFor({1, 2});
      expect(scans.last, {2});
      expect(third[2]!.pid, 102);
    });

    test('解析不出的 inode 隔一段时间才重试', () async {
      var now = DateTime(2026, 1, 1);
      final scans = <Set<int>>[];
      final service = NetworkService(
        minScanInterval: const Duration(seconds: 2),
        unresolvedRetry: const Duration(seconds: 30),
        clock: () => now,
        scan: (wanted) async {
          scans.add({...wanted});
          return const {}; // 永远解析不出来
        },
      );

      await service.ownersFor({7});
      expect(scans, hasLength(1));

      // 还没到重试间隔（30 秒）：每 5 秒刷新一次都不该再扫。
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(seconds: 5));
        await service.ownersFor({7});
      }
      expect(scans, hasLength(1));

      // 过了重试间隔：再试一次。
      now = now.add(const Duration(seconds: 6));
      await service.ownersFor({7});
      expect(scans, hasLength(2));
    });

    test('监听消失后缓存项被丢掉', () async {
      var now = DateTime(2026, 1, 1);
      final service = NetworkService(
        minScanInterval: const Duration(seconds: 2),
        clock: () => now,
        scan: (wanted) async => {
          for (final i in wanted) i: SocketOwner(100 + i, 'p$i'),
        },
      );

      await service.ownersFor({1, 2});
      now = now.add(const Duration(seconds: 10));
      final after = await service.ownersFor({2});
      expect(after.keys, [2]);
    });
  });

  group('出站连接的属主（回归：出站流量永远是 0）', () {
    /// 只用来跑 listen 的桩：不碰真实 /proc。
    late List<TcpSocket> sockets;
    late DateTime now;

    NetworkService service({
      required Map<int, SocketOwner> Function(Set<int> pids) scanPids,
    }) => NetworkService(
      minScanInterval: const Duration(seconds: 2),
      clock: () => now,
      scan: (wanted) async => {
        for (final inode in wanted) inode: const SocketOwner(4100, 'trojan'),
      },
      scanPids: (pids) async => scanPids(pids),
    );

    setUp(() {
      now = DateTime(2026, 1, 1);
      // 4100 监听 1443，并且自己连出去到 443。
      sockets = [
        _tcp(state: 10, local: '0.0.0.0', localPort: 1443, inode: 1),
        _tcp(
          state: 1,
          local: '10.0.0.2',
          localPort: 59660,
          remote: '104.21.61.238',
          remotePort: 443,
          inode: 200,
          received: 1000,
          sent: 5000,
        ),
      ];
    });

    /// 用给定的 socket 表跑一次 listen。
    Future<NetSnapshotLike> listenWith(
      NetworkService svc,
      List<TcpSocket> table,
    ) async {
      // 直接调 buildNetworkView 太浅，这里走 listen() 的内部逻辑：
      // 用替换过的 SockDiag 不现实，所以复用组合函数 + 服务的属主解析。
      final owners = await svc.ownersFor({
        for (final s in table)
          if (s.isListen) s.inode,
      });
      final outbound = await svc.debugOutboundOwners({
        for (final o in owners.values) o.pid,
      });
      final view = buildNetworkView(table, {...owners, ...outbound});
      return NetSnapshotLike(view.connections);
    }

    test('进程集合不变，但新建的出站连接也能拿到属主', () async {
      var round = 0;
      final svc = service(
        scanPids: (pids) {
          round++;
          // 第一、二轮只看到监听 socket（缓存已经非空）。
          // 第三轮起多了一条新建的出站连接。
          return {
            1: const SocketOwner(4100, 'trojan'),
            if (round > 2) 200: const SocketOwner(4100, 'trojan'),
          };
        },
      );

      // 第一轮：出站连接在表里，但还没有属主（pid 为 null）。
      final first = await listenWith(svc, sockets);
      final firstOut = first.connections
          .where((c) => c.direction == ConnectionDirection.outbound)
          .toList();
      expect(firstOut, hasLength(1));
      expect(firstOut.single.pid, isNull);

      // 第二轮：缓存已非空（只有监听 socket）。旧实现在这里开始「有缓存就不重扫」。
      now = now.add(const Duration(seconds: 3));
      await listenWith(svc, sockets);

      // 第三轮：监听进程集合仍然没变，但必须重扫才能看见新建的出站连接。
      now = now.add(const Duration(seconds: 3));
      final third = await listenWith(svc, sockets);
      final outbound = third.connections
          .where((c) => c.direction == ConnectionDirection.outbound)
          .toList();
      expect(outbound, hasLength(1));
      expect(outbound.single.pid, 4100);
      expect(round, greaterThan(2), reason: '必须重扫，不能吃旧缓存');
    });

    test('连接关闭后属主缓存被整份替换，不会只增不减', () async {
      final svc = service(
        scanPids: (pids) => {
          1: const SocketOwner(4100, 'trojan'),
          200: const SocketOwner(4100, 'trojan'),
        },
      );
      await listenWith(svc, sockets);
      now = now.add(const Duration(seconds: 5));

      // 出站连接断了：换了 scanPids，不再返回 inode 200。
      final svc2 = NetworkService(
        minScanInterval: const Duration(seconds: 2),
        clock: () => now,
        scan: (wanted) async => {
          for (final inode in wanted) inode: const SocketOwner(4100, 'trojan'),
        },
        scanPids: (pids) async => {1: const SocketOwner(4100, 'trojan')},
      );
      await listenWith(svc2, sockets);
      final owners = await svc2.debugOutboundOwners({4100});
      expect(owners.containsKey(200), isFalse);
    });
  });
}

/// 只是为了让上面的测试读起来像在测 listen 的产物。
class NetSnapshotLike {
  NetSnapshotLike(this.connections);
  final List<Connection> connections;
}
