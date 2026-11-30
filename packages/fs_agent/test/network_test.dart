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
      expect(ssh.uploadBytes, 1500);
      expect(ssh.downloadBytes, 3700);

      final first = view.connections.firstWhere((c) => c.remotePort == 5001);
      expect(first.pid, 2001);
      expect(first.name, 'sshd');
      expect(first.uploadBytes, 1000);
      expect(first.downloadBytes, 3000);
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
}
