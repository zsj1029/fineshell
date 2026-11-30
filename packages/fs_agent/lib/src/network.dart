/// 网络页的数据：监听端口、已建立的连接、每条连接的收发字节数，以及属主进程。
///
/// 全部由 agent 直接读取，不调用 `ss`、`netstat` 等外部命令：
///   - TCP 表：netlink `sock_diag`（见 sockdiag.dart），同时给出字节数；
///   - 属主进程：遍历 `/proc/<pid>/fd`，把 `socket:[inode]` 对回 inode；
///   - 进程名：`/proc/<pid>/comm`。
library;

import 'dart:io';

import 'package:fs_protocol/fs_protocol.dart';

import 'sockdiag.dart';

/// 通配地址：监听它的端口，接的是所有地址上的连接。
bool isWildcardAddress(String address) =>
    address == '0.0.0.0' || address == '::' || address == '*';

/// 一条连接是否归属于某个监听：端口相同，且监听地址是通配或与连接的本地地址相同。
///
/// 通配监听（如 `0.0.0.0:22`）接的是所有地址上的连接，它们的本地地址是
/// `192.168.1.5:22` 这样的具体地址，不能按地址字面相等来判断。
bool listenerOwns(
  String listenAddress,
  int listenPort,
  String localAddress,
  int localPort,
) {
  if (localPort != listenPort) return false;
  return isWildcardAddress(listenAddress) || localAddress == listenAddress;
}

/// `/proc/<pid>/fd/<n>` 的链接目标：`socket:[12345]` → 12345；其他返回 null。
int? parseSocketLink(String target) {
  final match = RegExp(r'^socket:\[(\d+)\]$').firstMatch(target);
  return match == null ? null : int.parse(match.group(1)!);
}

/// socket 的属主进程。
class SocketOwner {
  const SocketOwner(this.pid, this.name);
  final int pid;
  final String name;
}

/// socket inode → 属主。读不到的进程（没有权限）直接跳过。
///
/// [wanted] 不为空时只收集这些 inode，**找齐就停**：一次调用只需要十几条
/// 连接，没必要把整机几千个 socket 都映射出来。真机实测，不过滤时一次调用
/// 要把所有进程的 fd 都建成对象（每次约 175 ms，反复调用会把 Dart 的堆推高
/// 到近百 MB 且不回落）。
Future<Map<int, SocketOwner>> socketOwners({
  String procRoot = '/proc',
  Set<int>? wanted,
}) async {
  final owners = <int, SocketOwner>{};
  if (wanted != null && wanted.isEmpty) return owners;
  final root = Directory(procRoot);
  if (!root.existsSync()) return owners;
  await for (final entry in root.list(followLinks: false)) {
    final name = entry.path.substring(
      entry.path.lastIndexOf(RegExp(r'[\\/]')) + 1,
    );
    final pid = int.tryParse(name);
    if (pid == null) continue;
    List<FileSystemEntity> fds;
    try {
      fds = Directory('$procRoot/$pid/fd').listSync();
    } on Object {
      continue; // 没有权限或进程已退出
    }
    String? comm;
    for (final fd in fds) {
      final String target;
      try {
        target = Link(fd.path).targetSync();
      } on Object {
        continue;
      }
      final inode = parseSocketLink(target);
      if (inode == null || owners.containsKey(inode)) continue;
      if (wanted != null && !wanted.contains(inode)) continue;
      comm ??= _readComm('$procRoot/$pid/comm');
      owners[inode] = SocketOwner(pid, comm ?? '?');
    }
    if (wanted != null && owners.length == wanted.length) break;
  }
  return owners;
}

String? _readComm(String path) {
  try {
    return File(path).readAsStringSync().trim();
  } on Object {
    return null;
  }
}

/// 一条监听端口。
class Listener {
  const Listener({
    required this.address,
    required this.port,
    required this.pid,
    required this.name,
    required this.connections,
    required this.remoteAddresses,
    required this.uploadBytes,
    required this.downloadBytes,
  });

  final String address;
  final int port;
  final int? pid;
  final String? name;

  /// 已建立的连接数。
  final int connections;

  /// 不同远端地址的个数（FinalShell 的「IP 数」）。
  final int remoteAddresses;

  /// 这个监听下所有连接的累计上传（客户端发来的字节）与下载（发给客户端的字节）。
  final int uploadBytes;
  final int downloadBytes;

  Map<String, Object?> toJson() => {
    'address': address,
    'port': port,
    'pid': pid,
    'name': name,
    'connections': connections,
    'remoteAddresses': remoteAddresses,
    'uploadBytes': uploadBytes,
    'downloadBytes': downloadBytes,
  };
}

/// 一条已建立的连接。
class Connection {
  const Connection({
    required this.localAddress,
    required this.localPort,
    required this.remoteAddress,
    required this.remotePort,
    required this.pid,
    required this.name,
    required this.uploadBytes,
    required this.downloadBytes,
  });

  final String localAddress;
  final int localPort;
  final String remoteAddress;
  final int remotePort;
  final int? pid;
  final String? name;

  /// 累计上传（客户端发来的字节）与下载（发给客户端的字节）。
  final int uploadBytes;
  final int downloadBytes;

  Map<String, Object?> toJson() => {
    'localAddress': localAddress,
    'localPort': localPort,
    'remoteAddress': remoteAddress,
    'remotePort': remotePort,
    'pid': pid,
    'name': name,
    'uploadBytes': uploadBytes,
    'downloadBytes': downloadBytes,
  };
}

/// 由内核的 TCP 表与属主表组装出监听与连接。纯函数（除了读 /proc 的部分已经在外面做完）。
({List<Listener> listeners, List<Connection> connections}) buildNetworkView(
  List<TcpSocket> sockets,
  Map<int, SocketOwner> owners, {
  int maxConnections = 2000,
}) {
  final established = [
    for (final s in sockets)
      if (s.isEstablished) s,
  ];
  final connections = [
    for (final s in established)
      Connection(
        localAddress: s.localAddress,
        localPort: s.localPort,
        remoteAddress: s.remoteAddress,
        remotePort: s.remotePort,
        pid: owners[s.inode]?.pid,
        name: owners[s.inode]?.name,
        uploadBytes: s.bytesReceived,
        downloadBytes: s.bytesSent,
      ),
  ];

  final listeners = <Listener>[];
  for (final l in sockets) {
    if (!l.isListen) continue;
    final owned = [
      for (final s in established)
        if (listenerOwns(
          l.localAddress,
          l.localPort,
          s.localAddress,
          s.localPort,
        ))
          s,
    ];
    final owner = owners[l.inode];
    listeners.add(
      Listener(
        address: l.localAddress,
        port: l.localPort,
        pid: owner?.pid,
        name: owner?.name,
        connections: owned.length,
        remoteAddresses: owned.map((s) => s.remoteAddress).toSet().length,
        uploadBytes: owned.fold(0, (sum, s) => sum + s.bytesReceived),
        downloadBytes: owned.fold(0, (sum, s) => sum + s.bytesSent),
      ),
    );
  }
  return (
    listeners: listeners,
    connections: connections.take(maxConnections).toList(),
  );
}

class NetworkService {
  NetworkService({
    this.maxConnections = 2000,
    this.procRoot = '/proc',
    this.minScanInterval = const Duration(seconds: 2),
    this.unresolvedRetry = const Duration(seconds: 60),
    Future<Map<int, SocketOwner>> Function(Set<int> wanted)? scan,
    DateTime Function()? clock,
  }) : _scan =
           scan ??
           ((wanted) => socketOwners(procRoot: procRoot, wanted: wanted)),
       _clock = clock ?? DateTime.now;

  /// 连接明细最多返回多少条，免得一次推太多。
  final int maxConnections;

  /// `/proc` 所在的目录（测试时可以指向别处）。
  final String procRoot;

  /// 两次扫描 `/proc` 之间至少隔多久（新 inode 的补扫也受它限制）。
  final Duration minScanInterval;

  /// 解析不出属主的 inode（内核 socket、别的命名空间）隔多久再试一次。
  ///
  /// 不记下它们的话，「缺项」永远非空，每次刷新都会触发一次全量扫描。
  final Duration unresolvedRetry;

  final Future<Map<int, SocketOwner>> Function(Set<int> wanted) _scan;
  final DateTime Function() _clock;

  /// inode → 属主。只保留当前还存在的监听 inode，随监听进程的生灭增减。
  Map<int, SocketOwner> _ownerCache = const {};
  DateTime _lastScanAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 尝试过解析的 inode → 时间（含解析失败的）。
  final Map<int, DateTime> _attemptedAt = {};

  /// 取这些 socket 的属主。
  ///
  /// **不做定时重扫**：监听 socket 的 inode 一旦解析出属主就不会变——监听
  /// 进程重启一定产生新 inode。所以只需要在出现新 inode 时扫一次，稳态下
  /// 一次都不扫。扫描是这里最贵的一步（遍历所有进程的 fd），真机实测：
  /// 定时重扫会把 Dart 的堆推到近百 MB 且不还给系统。
  Future<Map<int, SocketOwner>> ownersFor(Set<int> wanted) async {
    // 丢掉已经消失的 inode，缓存不会随进程生灭无限增长。
    if (_ownerCache.keys.any((inode) => !wanted.contains(inode))) {
      _ownerCache = {
        for (final entry in _ownerCache.entries)
          if (wanted.contains(entry.key)) entry.key: entry.value,
      };
      _attemptedAt.removeWhere((inode, _) => !wanted.contains(inode));
    }

    final now = _clock();
    final retry = [
      for (final inode in wanted)
        if (!_ownerCache.containsKey(inode) &&
            now.difference(_attemptedAt[inode] ?? DateTime(0)) >=
                unresolvedRetry)
          inode,
    ];
    if (retry.isEmpty || now.difference(_lastScanAt) < minScanInterval) {
      return _ownerCache;
    }

    final found = await _scan(retry.toSet());
    if (_netLog) {
      stderr.writeln(
        '[net] scan wanted=${retry.length} found=${found.length} '
        'cache=${_ownerCache.length}',
      );
    }
    for (final inode in retry) {
      _attemptedAt[inode] = now;
    }
    _ownerCache = {..._ownerCache, ...found};
    _lastScanAt = now;
    return _ownerCache;
  }

  Future<Object?> listen(Object? params, RpcCall call) async {
    if (!Platform.isLinux) {
      return {
        'listeners': const <Object?>[],
        'connections': const <Object?>[],
        'unsupported': '网络页目前只支持 Linux 远端',
      };
    }
    final List<TcpSocket> sockets;
    try {
      if (_netLog) {
        final watch = Stopwatch()..start();
        sockets = [
          ...SockDiag.dumpTcp(SockDiag.afInet),
          ...SockDiag.dumpTcp(SockDiag.afInet6),
        ];
        stderr.writeln(
          '[net] dump ${sockets.length} sockets ${watch.elapsedMilliseconds}ms',
        );
      } else {
        sockets = [
          ...SockDiag.dumpTcp(SockDiag.afInet),
          ...SockDiag.dumpTcp(SockDiag.afInet6),
        ];
      }
    } on Object catch (error) {
      throw RpcError(
        RpcError.applicationError,
        '读取连接表失败：$error',
        data: {'type': 'SockDiagFailed'},
      );
    }
    // 只给**监听**找属主：界面只在监听表里显示进程名（FinalShell 的连接
    // 明细本来就没有这一列）。监听 socket 的 inode 长期不变，缓存一次之后
    // 稳态下几乎不再扫 /proc；而连接每时每刻都在新建，若为它们解析属主，
    // 等于每轮刷新都要全量扫一遍（真机实测：堆会涨到近百 MB 且不回落）。
    final owners = await ownersFor({
      for (final socket in sockets)
        if (socket.isListen) socket.inode,
    });
    final view = buildNetworkView(
      sockets,
      owners,
      maxConnections: maxConnections,
    );
    return {
      'listeners': [for (final l in view.listeners) l.toJson()],
      'connections': [for (final c in view.connections) c.toJson()],
    };
  }

  Map<String, RpcHandler> handlers() => {Methods.netListen: listen};
}

/// 诊断开关：FS_NET_LOG=1 时把扫描情况写到 stderr。
final bool _netLog = Platform.environment['FS_NET_LOG'] == '1';
