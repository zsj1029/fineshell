import 'package:fineshell/monitor/monitor_page.dart';
import 'package:fineshell/network/network_panel.dart';
import 'package:fs_client/fs_client.dart';
import 'package:flutter_test/flutter_test.dart';

ProcessInfo _p(
  int pid,
  String user,
  int memory,
  double cpu,
  String command,
  String path,
) => ProcessInfo(
  pid: pid,
  user: user,
  memory: memory,
  cpu: cpu,
  command: command,
  executable: path,
);

NetListener _l(
  String address,
  int port, {
  int? pid,
  String? name,
  int connections = 0,
  int ips = 0,
  int upload = 0,
  int download = 0,
}) => NetListener(
  address: address,
  port: port,
  pid: pid,
  name: name,
  connections: connections,
  remoteAddresses: ips,
  uploadRate: upload,
  downloadRate: download,
);

NetConnection _c(
  String local,
  int localPort,
  String remote,
  int remotePort, {
  int upload = 0,
  int download = 0,
  int? pid,
  NetDirection direction = NetDirection.inbound,
}) => NetConnection(
  localAddress: local,
  localPort: localPort,
  remoteAddress: remote,
  remotePort: remotePort,
  pid: pid,
  name: null,
  uploadRate: upload,
  downloadRate: download,
  direction: direction,
);

void main() {
  group('进程表排序', () {
    final items = [
      _p(300, 'www-data', 1000, 1.5, 'nginx', '/usr/sbin/nginx'),
      _p(100, 'root', 5000, 0.2, 'sshd', '/usr/sbin/sshd'),
      _p(200, 'root', 3000, 9.0, 'python3', '/usr/bin/python3'),
    ];

    test('按 PID', () {
      expect(sortProcesses(items, ProcessSort.pid, true).map((p) => p.pid), [
        100,
        200,
        300,
      ]);
      expect(sortProcesses(items, ProcessSort.pid, false).map((p) => p.pid), [
        300,
        200,
        100,
      ]);
    });

    test('按内存 / CPU', () {
      expect(
        sortProcesses(items, ProcessSort.memory, false).map((p) => p.memory),
        [5000, 3000, 1000],
      );
      expect(sortProcesses(items, ProcessSort.cpu, false).map((p) => p.cpu), [
        9.0,
        1.5,
        0.2,
      ]);
    });

    test('按用户 / 名称 / 位置（不区分大小写）', () {
      expect(sortProcesses(items, ProcessSort.user, true).map((p) => p.user), [
        'root',
        'root',
        'www-data',
      ]);
      expect(
        sortProcesses(items, ProcessSort.command, true).map((p) => p.command),
        ['nginx', 'python3', 'sshd'],
      );
      expect(
        sortProcesses(items, ProcessSort.path, true).map((p) => p.executable),
        ['/usr/bin/python3', '/usr/sbin/nginx', '/usr/sbin/sshd'],
      );
    });

    test('不改动传入的列表', () {
      final copy = [...items];
      sortProcesses(items, ProcessSort.pid, false);
      expect(items.map((p) => p.pid), copy.map((p) => p.pid));
    });
  });

  group('网络页排序', () {
    final listeners = [
      _l(
        '0.0.0.0',
        22,
        pid: 515,
        name: 'sshd',
        connections: 3,
        ips: 1,
        upload: 100,
        download: 900,
      ),
      _l(
        '0.0.0.0',
        80,
        pid: 700,
        name: 'nginx',
        connections: 10,
        ips: 4,
        upload: 5000,
        download: 100,
      ),
      _l('127.0.0.1', 631, pid: 900, name: 'cupsd'),
    ];

    test('按端口 / 上传 / 连接数 / IP 数 / 名称 / PID / 地址', () {
      expect(
        sortListeners(listeners, NetListenerSort.port, true).map((l) => l.port),
        [22, 80, 631],
      );
      expect(
        sortListeners(
          listeners,
          NetListenerSort.upload,
          false,
        ).map((l) => l.uploadRate),
        [5000, 100, 0],
      );
      expect(
        sortListeners(
          listeners,
          NetListenerSort.connections,
          false,
        ).map((l) => l.connections),
        [10, 3, 0],
      );
      expect(
        sortListeners(
          listeners,
          NetListenerSort.remoteAddresses,
          false,
        ).map((l) => l.remoteAddresses),
        [4, 1, 0],
      );
      expect(
        sortListeners(listeners, NetListenerSort.name, true).map((l) => l.name),
        ['cupsd', 'nginx', 'sshd'],
      );
      expect(
        sortListeners(listeners, NetListenerSort.pid, true).map((l) => l.pid),
        [515, 700, 900],
      );
      expect(
        sortListeners(
          listeners,
          NetListenerSort.address,
          true,
        ).map((l) => l.address),
        ['0.0.0.0', '0.0.0.0', '127.0.0.1'],
      );
    });

    test('连接：本地/远端/端口/上传/下载/位置', () {
      final connections = [
        _c('10.0.0.2', 22, '1.1.1.1', 5000, upload: 10, download: 300),
        _c('10.0.0.2', 22, '2.2.2.2', 4000, upload: 99, download: 1),
      ];
      expect(
        sortConnections(
          connections,
          NetConnectionSort.remotePort,
          true,
        ).map((c) => c.remotePort),
        [4000, 5000],
      );
      expect(
        sortConnections(
          connections,
          NetConnectionSort.upload,
          false,
        ).map((c) => c.uploadRate),
        [99, 10],
      );
      // 位置：按归属地文字排（回调决定顺序）。'中国' < '美国'（按码位）。
      final byLocation = sortConnections(
        connections,
        NetConnectionSort.location,
        true,
        locate: (ip) => ip == '2.2.2.2' ? '中国' : '美国',
      );
      expect(byLocation.first.remoteAddress, '2.2.2.2');
    });
  });

  group('连接按方向分组', () {
    final listener = _l('0.0.0.0', 1443, pid: 4100, name: 'trojan-rust');
    final all = [
      // 入站：别人连到 1443
      _c('127.0.0.1', 1443, '127.0.0.1', 40336, pid: 4100),
      // 出站：同一进程连到 Cloudflare:443（本地是临时端口）
      _c(
        '192.168.1.5',
        59660,
        '104.21.61.238',
        443,
        pid: 4100,
        direction: NetDirection.outbound,
      ),
      // 别的进程的出站，不属于这个监听
      _c(
        '192.168.1.5',
        50000,
        '1.1.1.1',
        443,
        pid: 9999,
        direction: NetDirection.outbound,
      ),
      // 别的端口的入站
      _c('127.0.0.1', 22, '127.0.0.1', 50001, pid: 4100),
    ];

    test('入站按端口归属，出站按 pid 归属', () {
      final grouped = connectionsForListener(listener, all);
      expect(grouped.inbound.map((c) => c.localPort), [1443]);
      expect(grouped.outbound.map((c) => c.remoteAddress), ['104.21.61.238']);
    });

    test('监听没有 pid 时不显示任何出站', () {
      final grouped = connectionsForListener(_l('0.0.0.0', 1443), all);
      expect(grouped.outbound, isEmpty);
      expect(grouped.inbound, hasLength(1));
    });

    test('通配监听认领任意本地地址上的同端口连接', () {
      final grouped = connectionsForListener(
        listener,
        [_c('10.1.2.3', 1443, '10.1.2.9', 5000)],
      );
      expect(grouped.inbound, hasLength(1));
    });
  });

  group('磁盘表排序', () {
    final disks = <(String, double, String)>[
      ('/boot', 2, '296M/435M'),
      ('/', 85, '147G/983G'),
      ('/data', 40, '400G/1T'),
    ];

    test('按使用率与路径', () {
      expect(sortDisks(disks, DiskSort.usage, false).map((d) => d.$1), [
        '/',
        '/data',
        '/boot',
      ]);
      expect(sortDisks(disks, DiskSort.path, true).map((d) => d.$1), [
        '/',
        '/boot',
        '/data',
      ]);
    });
  });
}
