/// 网络页的数据：监听端口、已建立的连接、每条连接的**当前收发速率**，以及属主进程。
///
/// 全部由 agent 直接读取，不调用 `ss`、`netstat` 等外部命令：
///   - TCP 表：netlink `sock_diag`（见 sockdiag.dart），内核只给累计字节；
///   - 速率：两次取表的差值除以间隔（见 [byteRates]），和 FinalShell 一样是周期速率；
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
///
/// [pids] 不为空时只看这几个进程（用来找「某个监听进程自己连出去」的
/// socket）。这时候是**有意的全量**：要把这个进程的所有 socket 都收进来，
/// 不能找齐 wanted 就停——出站连接的 inode 事先并不知道。
Future<Map<int, SocketOwner>> socketOwners({
  String procRoot = '/proc',
  Set<int>? wanted,
  Set<int>? pids,
}) async {
  final owners = <int, SocketOwner>{};
  if (wanted != null && wanted.isEmpty) return owners;
  if (pids != null && pids.isEmpty) return owners;
  final root = Directory(procRoot);
  if (!root.existsSync()) return owners;

  // pids 模式直接遍历这几个 pid，不扫整个 /proc：网络页每次刷新都要走这条路，
  // 而 /proc 下几百个进程里绝大多数跟我们无关。
  if (pids != null) {
    for (final pid in pids) {
      _collectPid(procRoot, pid, owners, wanted: wanted);
    }
    return owners;
  }

  await for (final entry in root.list(followLinks: false)) {
    final name = entry.path.substring(
      entry.path.lastIndexOf(RegExp(r'[\\/]')) + 1,
    );
    final pid = int.tryParse(name);
    if (pid == null) continue;
    _collectPid(procRoot, pid, owners, wanted: wanted);
    if (wanted != null && owners.length == wanted.length) break;
  }
  return owners;
}

/// 把一个进程 fd 里的 socket inode 收进 [owners]。
///
/// [wanted] 为 null 时收全部（pids 模式：出站连接的 inode 事先不知道），
/// 否则只收列表里的。
void _collectPid(
  String procRoot,
  int pid,
  Map<int, SocketOwner> owners, {
  Set<int>? wanted,
}) {
  List<FileSystemEntity> fds;
  try {
    fds = Directory('$procRoot/$pid/fd').listSync();
  } on Object {
    return; // 没有权限或进程已退出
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
    required this.uploadRate,
    required this.downloadRate,
  });

  final String address;
  final int port;
  final int? pid;
  final String? name;

  /// 已建立的连接数。
  final int connections;

  /// 不同远端地址的个数（FinalShell 的「IP 数」）。
  final int remoteAddresses;

  /// 这个监听下所有连接的**当前速率**（字节/秒）：上传是客户端发来的，
  /// 下载是发给客户端的。跟 FinalShell 一样是周期速率，不是累计总量。
  final int uploadRate;
  final int downloadRate;

  Map<String, Object?> toJson() => {
    'address': address,
    'port': port,
    'pid': pid,
    'name': name,
    'connections': connections,
    'remoteAddresses': remoteAddresses,
    'uploadBytesPerSecond': uploadRate,
    'downloadBytesPerSecond': downloadRate,
  };
}

/// 一条连接的方向。
///
/// FinalShell 的网络页里，同一个进程会同时出现「别人连进来的」和「它自己
/// 连出去的」两种。只看本地端口是否等于监听端口，会把后者全部漏掉。
enum ConnectionDirection {
  /// 别人连到这个进程的监听端口。
  inbound,

  /// 这个进程主动连出去的。
  outbound,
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
    required this.uploadRate,
    required this.downloadRate,
    required this.direction,
  });

  final String localAddress;
  final int localPort;
  final String remoteAddress;
  final int remotePort;
  final int? pid;
  final String? name;

  /// 当前速率（字节/秒）。不是累计：累计值会一直涨，看不出「现在在传什么」。
  final int uploadRate;
  final int downloadRate;

  /// 入站还是出站。
  final ConnectionDirection direction;

  Map<String, Object?> toJson() => {
    'localAddress': localAddress,
    'localPort': localPort,
    'remoteAddress': remoteAddress,
    'remotePort': remotePort,
    'pid': pid,
    'name': name,
    'uploadBytesPerSecond': uploadRate,
    'downloadBytesPerSecond': downloadRate,
    'direction': direction.name,
  };
}

/// 一个 socket 在两次取表之间的收发速率（字节/秒）。
class ByteRate {
  const ByteRate(this.upload, this.download);

  final int upload;
  final int download;

  static const zero = ByteRate(0, 0);
}

/// 由相邻两次取到的 TCP 表算出每个 socket 的当前速率。
///
/// 内核只给累计字节（`tcp_info.bytes_received/bytes_sent`），速率必须自己
/// 做差：这是监控类面板最常见的错误之一——直接把累计值当速率显示，数字
/// 只会单调上涨，看不出「此刻」的流量。
///
/// [previous] 是上次的 `inode → (收, 发)`。[elapsed] 是两次取表的间隔。
/// 新出现的 socket 没有基线，速率记 0（下一轮才有值）；字节数倒退（socket
/// 被复用、连接重建）也记 0，不出现负数。
Map<int, ByteRate> byteRates(
  List<TcpSocket> sockets, {
  required Map<int, (int, int)> previous,
  required Duration elapsed,
}) {
  final seconds = elapsed.inMicroseconds / 1e6;
  if (seconds <= 0.05) return const {};
  final rates = <int, ByteRate>{};
  for (final socket in sockets) {
    final before = previous[socket.inode];
    if (before == null) continue;
    final up = socket.bytesReceived - before.$1;
    final down = socket.bytesSent - before.$2;
    rates[socket.inode] = ByteRate(
      up <= 0 ? 0 : (up / seconds).round(),
      down <= 0 ? 0 : (down / seconds).round(),
    );
  }
  return rates;
}

/// 由内核的 TCP 表与属主表组装出监听与连接。纯函数（除了读 /proc 的部分已经在外面做完）。
///
/// [owners] 里除了监听 socket，也可以带**连接 socket** 的属主——带了的连接
/// 才有 `pid`/`name`，界面才能按进程把它们归到某个监听下面（出站连接就是
/// 靠这个挂到进程上的）。
({List<Listener> listeners, List<Connection> connections}) buildNetworkView(
  List<TcpSocket> sockets,
  Map<int, SocketOwner> owners, {
  int maxConnections = 2000,
  Map<int, ByteRate> rates = const {},
}) {
  final established = [
    for (final s in sockets)
      if (s.isEstablished) s,
  ];
  // 哪些本地端口是监听端口：用来判断一条连接是不是「别人连进来的」。
  final listeningPorts = {
    for (final s in sockets)
      if (s.isListen) s.localPort,
  };
  final connections = [
    for (final s in established)
      Connection(
        localAddress: s.localAddress,
        localPort: s.localPort,
        remoteAddress: s.remoteAddress,
        remotePort: s.remotePort,
        pid: owners[s.inode]?.pid,
        name: owners[s.inode]?.name,
        uploadRate: rates[s.inode]?.upload ?? 0,
        downloadRate: rates[s.inode]?.download ?? 0,
        // 本地端口是本机在监听的那个端口 → 入站；否则是进程连出去的。
        direction: listeningPorts.contains(s.localPort)
            ? ConnectionDirection.inbound
            : ConnectionDirection.outbound,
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
        uploadRate: owned.fold(0, (sum, s) => sum + (rates[s.inode]?.upload ?? 0)),
        downloadRate: owned.fold(
          0,
          (sum, s) => sum + (rates[s.inode]?.download ?? 0),
        ),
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
    Future<Map<int, SocketOwner>> Function(Set<int> pids)? scanPids,
    DateTime Function()? clock,
  }) : _scan =
           scan ??
           ((wanted) => socketOwners(procRoot: procRoot, wanted: wanted)),
       _scanPids =
           scanPids ?? ((pids) => socketOwners(procRoot: procRoot, pids: pids)),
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
  final Future<Map<int, SocketOwner>> Function(Set<int> pids) _scanPids;
  final DateTime Function() _clock;

  /// inode → 属主。只保留当前还存在的监听 inode，随监听进程的生灭增减。
  Map<int, SocketOwner> _ownerCache = const {};
  DateTime _lastScanAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// 尝试过解析的 inode → 时间（含解析失败的）。
  final Map<int, DateTime> _attemptedAt = {};

  /// 上次取表时每个 socket 的累计字节，用来算这一轮的速率。
  Map<int, (int, int)> _lastBytes = const {};

  /// 上次取表的时间。
  DateTime? _lastSampleAt;

  /// 上一轮的速率。间隔太短（同一秒内被问了两次）时直接沿用，避免算出 0。
  Map<int, ByteRate> _lastRates = const {};

  /// 两次取表的间隔超过这么久，就不再把差值当「当前速率」——
  /// 页面关了几分钟再打开时，用几分钟的平均值冒充实时速率会误导。
  static const maxRateWindow = Duration(seconds: 30);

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

  /// 监听进程名下所有 socket 的属主（含它们连出去的连接）。
  ///
  /// 只扫 [pids] 这几个进程的 fd，所以可以按 [minScanInterval] 一直重扫：
  /// 代价是「监听进程数 × 一次 fd 列举」，几十个进程也远比全机扫描便宜。
  ///
  /// **必须重扫**：出站连接每时每刻都在新建，inode 会变；只看「进程集合变没变」
  /// 会让新连接永远拿不到属主（pid 为 null），界面就按 pid 归不到监听上，
  /// 出站页签永远是空的。早期版本就是这么错的。
  Map<int, SocketOwner> _outboundCache = const {};
  DateTime _outboundAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<Map<int, SocketOwner>> _outboundOwners(Set<int> pids) async {
    if (pids.isEmpty) {
      _outboundCache = const {};
      return const {};
    }
    final now = _clock();
    if (now.difference(_outboundAt) < minScanInterval) return _outboundCache;
    _outboundAt = now;
    final found = await _scanPids(pids);
    // 整份替换：上一个进程已经关掉的连接不该留在缓存里，否则缓存只增不减。
    _outboundCache = found;
    if (_netLog) {
      stderr.writeln(
        '[net] outbound pids=${pids.length} sockets=${found.length}',
      );
    }
    return found;
  }

  /// 测试用：直接取一次「监听进程名下 socket」的属主。
  /// 不标 `@visibleForTesting`，免得为一个测试引入 meta 依赖。
  Future<Map<int, SocketOwner>> debugOutboundOwners(Set<int> pids) =>
      _outboundOwners(pids);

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
    // 1. 监听 socket 的属主（只给了 inode，找齐就停，稳态几乎不扫）。
    final listenerOwners = await ownersFor({
      for (final socket in sockets)
        if (socket.isListen) socket.inode,
    });

    // 2. 监听进程**自己连出去**的 socket。
    //
    // 只扫那几个 pid 的 fd，不是全机扫描：进程数很少，代价可接受；而如果
    // 给所有连接都解析属主，等于每轮全量扫 /proc（真机实测堆涨到 110 MB）。
    // 结果按 pid 缓存到下次进程生灭，稳态下不再扫。
    final listenerPids = {
      for (final owner in listenerOwners.values) owner.pid,
    };
    final outbound = await _outboundOwners(listenerPids);

    final owners = {...listenerOwners, ...outbound};

    // 速率要用相邻两次取表的差值：内核给的只是累计字节。
    final now = _clock();
    final previousAt = _lastSampleAt;
    final bytes = <int, (int, int)>{
      for (final socket in sockets)
        socket.inode: (socket.bytesReceived, socket.bytesSent),
    };
    Map<int, ByteRate> rates;
    if (previousAt == null) {
      rates = const {}; // 第一次取表：没有基线，速率全是 0。
    } else {
      final elapsed = now.difference(previousAt);
      if (elapsed < const Duration(milliseconds: 200)) {
        // 同一瞬间被问了两次（切换页面、手动刷新）：沿用上一轮，
        // 否则会有大半条连接停在 0。
        rates = _lastRates;
      } else if (elapsed > maxRateWindow) {
        rates = const {};
      } else {
        rates = byteRates(sockets, previous: _lastBytes, elapsed: elapsed);
      }
    }
    _lastBytes = bytes;
    _lastSampleAt = now;
    _lastRates = rates;

    final view = buildNetworkView(
      sockets,
      owners,
      maxConnections: maxConnections,
      rates: rates,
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
