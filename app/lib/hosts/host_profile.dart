/// 主机配置：用户保存的连接列表。
///
/// 和 FinalShell 一样，主机是最核心的数据：分组、名称、地址、端口、
/// 用户名、认证方式、远端 agent 路径。密码这类凭据不放进这个文件
/// （见下面 [HostProfile.authRef]）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ChangeNotifier;

/// 怎么登录。
enum AuthMethod {
  /// 交给系统 ssh 自己的配置（`~/.ssh/config`、ssh-agent、默认密钥）。
  /// 最省事，也是最安全的一种：应用完全不接触凭据。
  sshConfig,

  /// 密码。密码本身存在系统凭据库，这里只记一个引用名。
  password,

  /// 私钥文件。
  privateKey,
}

/// 一台保存下来的主机。
class HostProfile {
  const HostProfile({
    required this.id,
    required this.name,
    required this.host,
    this.port = 22,
    this.username,
    this.auth = AuthMethod.sshConfig,
    this.privateKeyPath,
    this.agentPath = 'fs-agent',
    this.group,
    this.color,
    this.lastConnectedAt,
    this.sessionId,
  });

  /// 稳定标识，增删改都不变（用创建时间戳的十六进制）。
  final String id;

  /// 显示名。为空时用 [host]。
  final String name;

  final String host;
  final int port;
  final String? username;
  final AuthMethod auth;

  /// [AuthMethod.privateKey] 时用。
  final String? privateKeyPath;

  /// 远端 agent 可执行文件（在 PATH 里就写名字）。
  final String agentPath;

  /// 分组名；null 表示未分组。
  final String? group;

  /// 标签色（ARGB 值）；null 用默认。
  final int? color;

  final DateTime? lastConnectedAt;

  /// 远端会话 id：重连时要用同一个，否则守护进程会当成另一个会话。
  ///
  /// 存在主机配置里而不是内存里：关掉应用再打开，也要能接回原来那个
  /// 会话（远端的终端、正在跑的命令都还在）。
  final String? sessionId;

  /// ssh 的目标地址：`user@host`，端口不是 22 时用 `-p` 另传。
  String get destination =>
      (username == null || username!.isEmpty) ? host : '$username@$host';

  /// 显示给用户的名字。
  String get displayName => name.isEmpty ? host : name;

  /// 登录方式的说明文字。
  String get authLabel => switch (auth) {
    AuthMethod.sshConfig => '跟随 ssh 配置',
    AuthMethod.password => '密码',
    AuthMethod.privateKey => '私钥',
  };

  HostProfile copyWith({
    String? name,
    String? host,
    int? port,
    String? username,
    AuthMethod? auth,
    String? privateKeyPath,
    String? agentPath,
    String? group,
    int? color,
    DateTime? lastConnectedAt,
    String? sessionId,
    bool clearGroup = false,
  }) => HostProfile(
    id: id,
    name: name ?? this.name,
    host: host ?? this.host,
    port: port ?? this.port,
    username: username ?? this.username,
    auth: auth ?? this.auth,
    privateKeyPath: privateKeyPath ?? this.privateKeyPath,
    agentPath: agentPath ?? this.agentPath,
    group: clearGroup ? null : (group ?? this.group),
    color: color ?? this.color,
    lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
    sessionId: sessionId ?? this.sessionId,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'host': host,
    'port': port,
    if (username != null) 'username': username,
    'auth': auth.name,
    if (privateKeyPath != null) 'privateKeyPath': privateKeyPath,
    'agentPath': agentPath,
    if (group != null) 'group': group,
    if (color != null) 'color': color,
    if (lastConnectedAt != null)
      'lastConnectedAt': lastConnectedAt!.toUtc().toIso8601String(),
    if (sessionId != null) 'sessionId': sessionId,
  };

  factory HostProfile.fromJson(Map<String, Object?> json) => HostProfile(
    id: json['id'] as String? ?? _newId(),
    name: json['name'] as String? ?? '',
    host: json['host'] as String? ?? '',
    port: (json['port'] as num?)?.toInt() ?? 22,
    username: json['username'] as String?,
    auth: AuthMethod.values.firstWhere(
      (value) => value.name == json['auth'],
      orElse: () => AuthMethod.sshConfig,
    ),
    privateKeyPath: json['privateKeyPath'] as String?,
    agentPath: json['agentPath'] as String? ?? 'fs-agent',
    group: json['group'] as String?,
    color: (json['color'] as num?)?.toInt(),
    lastConnectedAt: DateTime.tryParse(
      json['lastConnectedAt'] as String? ?? '',
    )?.toLocal(),
    sessionId: json['sessionId'] as String?,
  );

  /// 生成一个不重复的 id：时间戳 + 序号，避免同一毫秒内连续新建撞车。
  static int _counter = 0;
  static String _newId() {
    final now = DateTime.now().microsecondsSinceEpoch;
    return '${now.toRadixString(36)}-${(_counter++).toRadixString(36)}';
  }

  /// 新建一台（自动分配 id）。
  factory HostProfile.create({
    required String host,
    String name = '',
    int port = 22,
    String? username,
    AuthMethod auth = AuthMethod.sshConfig,
    String agentPath = 'fs-agent',
    String? group,
  }) => HostProfile(
    id: _newId(),
    name: name,
    host: host,
    port: port,
    username: username,
    auth: auth,
    agentPath: agentPath,
    group: group,
  );
}

/// 主机列表的存取。
///
/// 格式刻意保持**可读的 JSON**：用户能用文本编辑器直接改，出问题时也
/// 容易看。文件损坏时保留原文件（改名为 `.broken`）而不是直接覆盖，
/// 免得用户的数据被一次解析失败抹掉。
class HostStore {
  HostStore({required this.file});

  /// 存到哪里。
  final String Function() file;

  /// 读全部主机；文件不存在返回空列表。
  List<HostProfile> load() {
    final path = file();
    final handle = _readFile(path);
    if (handle == null) return [];
    final json = _decode(handle);
    if (json == null) {
      // 解析失败：留一份备份，再从空列表开始，不静默丢数据。
      _quarantine(path);
      return [];
    }
    final hosts = (json['hosts'] as List?)
        ?.whereType<Map>()
        .map((entry) => HostProfile.fromJson(entry.cast<String, Object?>()))
        .toList();
    return hosts ?? [];
  }

  /// 写全部主机（原子替换：先写临时文件再改名）。
  void save(List<HostProfile> hosts) {
    final path = file();
    final directory = _parentOf(path);
    directory.createSync(recursive: true);
    final json = const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'hosts': [for (final host in hosts) host.toJson()],
    });
    final temporary = File('$path.tmp');
    temporary.writeAsStringSync(json, flush: true);
    temporary.renameSync(path);
  }

  // --- 下面几个只在 IO 平台可用；测试用内存实现覆盖。 ---

  static dynamic _readFile(String path) {
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  /// 解析；**空内容**返回空对象而不是 null——空文件不是损坏文件，
  /// 不该被隔离（用户清空内容时很常见）。
  static Map<String, Object?>? _decode(Object? text) {
    if (text is! String) return null;
    if (text.trim().isEmpty) return const {};
    try {
      final json = jsonDecode(text);
      return json is Map ? json.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  static void _quarantine(String path) {
    try {
      File(path).renameSync('$path.broken');
    } on Object {
      // 连改名都失败就算了，下次保存会覆盖。
    }
  }

  static Directory _parentOf(String path) {
    final index = path.lastIndexOf(RegExp(r'[\\/]'));
    return Directory(index <= 0 ? '.' : path.substring(0, index));
  }
}

/// 主机列表的变更通知（给界面用）。
///
/// 把「存储」和「通知」分开：存储只管字节，这个类管顺序与通知。
class HostList extends ChangeNotifier {
  HostList({required this.store}) : _hosts = store.load();

  final HostStore store;
  List<HostProfile> _hosts;

  /// 按分组排好序的主机：未分组的在前，然后按组名。
  List<HostProfile> get hosts => List.unmodifiable(_hosts);

  /// 已有的分组名（去重，按首次出现的顺序）。
  ///
  /// 不按字符串排序：中文组名按码点排会得到用户看不懂的顺序。
  List<String> get groups {
    final seen = <String>{};
    return [
      for (final host in _hosts)
        if (host.group != null &&
            host.group!.isNotEmpty &&
            seen.add(host.group!))
          host.group!,
    ];
  }

  /// 按分组归类；`null` 是未分组。
  Map<String?, List<HostProfile>> get byGroup {
    final result = <String?, List<HostProfile>>{};
    for (final host in _hosts) {
      final group = (host.group?.isEmpty ?? true) ? null : host.group;
      (result[group] ??= []).add(host);
    }
    // 未分组在前；其余按**首次出现的顺序**，而不是按字符串排。
    // 按码点排序会把中文组名排得莫名其妙（「生产」会排在「测试」之后），
    // 而用户心里的顺序通常就是自己添加的顺序。
    final ordered = <String?, List<HostProfile>>{};
    if (result.containsKey(null)) ordered[null] = result[null]!;
    for (final key in result.keys) {
      if (key != null) ordered[key] = result[key]!;
    }
    return ordered;
  }

  HostProfile? byId(String id) {
    for (final host in _hosts) {
      if (host.id == id) return host;
    }
    return null;
  }

  void add(HostProfile profile) {
    _hosts = [..._hosts, profile];
    _persist();
  }

  void update(HostProfile profile) {
    _hosts = [
      for (final host in _hosts) host.id == profile.id ? profile : host,
    ];
    _persist();
  }

  void remove(String id) {
    _hosts = _hosts.where((host) => host.id != id).toList();
    _persist();
  }

  /// 记录一次成功连接，用于「最近使用」排序。
  void markConnected(String id) {
    final profile = byId(id);
    if (profile == null) return;
    update(profile.copyWith(lastConnectedAt: DateTime.now()));
  }

  /// 最近连接过的主机（按时间倒序）。
  List<HostProfile> get recent {
    final connected = _hosts
        .where((host) => host.lastConnectedAt != null)
        .toList()
      ..sort((a, b) => b.lastConnectedAt!.compareTo(a.lastConnectedAt!));
    return connected;
  }

  void _persist() {
    store.save(_hosts);
    notifyListeners();
  }
}
