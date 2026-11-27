/// 版本区间与能力协商。
library;

/// 一个协议版本区间，闭区间。
final class ProtocolRange {
  const ProtocolRange(this.min, this.max) : assert(min <= max, 'min <= max');

  final int min;
  final int max;

  factory ProtocolRange.fromJson(Object? json) {
    if (json is! Map) {
      throw FormatException('协议区间应为对象，得到 $json');
    }
    final min = json['min'];
    final max = json['max'];
    if (min is! num || max is! num) {
      throw const FormatException('协议区间缺少 min/max');
    }
    return ProtocolRange(min.toInt(), max.toInt());
  }

  /// 两个区间的交集最大值；没有交集返回 null。
  int? negotiate(ProtocolRange other) {
    final low = min > other.min ? min : other.min;
    final high = max < other.max ? max : other.max;
    return low <= high ? high : null;
  }

  Map<String, Object?> toJson() => {'min': min, 'max': max};

  @override
  String toString() => '[$min,$max]';
}

/// 握手失败。
class HandshakeException implements Exception {
  const HandshakeException(this.message, {this.remote});

  final String message;

  /// 对端报来的 hello 结果（如果有），便于显示「对方的版本是多少」。
  final Map<String, Object?>? remote;

  @override
  String toString() => message;
}

/// 采集器的可用性；缺权限时说明缺什么，而不是静默少数据。
final class CollectorAvailability {
  const CollectorAvailability.available() : ok = true, reason = null;

  const CollectorAvailability.degraded(String this.reason) : ok = false;

  final bool ok;

  /// 不可用或降级的原因（`needs root or CAP_SYS_RAWIO`）。
  final String? reason;

  Map<String, Object?> toJson() => ok ? {} : {'reason': reason};

  factory CollectorAvailability.fromJson(Object? json) {
    if (json is Map && json['reason'] is String) {
      return CollectorAvailability.degraded(json['reason'] as String);
    }
    return const CollectorAvailability.available();
  }
}

/// 主机给自己报的身份，客户端据此选择路径拼接方式等。
final class HostInfo {
  const HostInfo({required this.os, required this.arch, required this.paths});

  final String os;
  final String arch;

  /// `posix` 或 `windows`。远端路径一律按这个拼，不用本机的 p.Context。
  final String paths;

  bool get isWindows => paths == 'windows';

  Map<String, Object?> toJson() => {'os': os, 'arch': arch, 'paths': paths};

  factory HostInfo.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('host 缺失');
    return HostInfo(
      os: json['os'] as String? ?? 'unknown',
      arch: json['arch'] as String? ?? 'unknown',
      paths: json['paths'] as String? ?? 'posix',
    );
  }
}

/// 客户端发起握手时带的参数。
final class HelloRequest {
  const HelloRequest({
    required this.client,
    required this.protocol,
    this.capabilities = const [],
  });

  final String client;
  final ProtocolRange protocol;
  final List<String> capabilities;

  Map<String, Object?> toJson() => {
    'client': client,
    'protocol': protocol.toJson(),
    'capabilities': capabilities,
  };

  factory HelloRequest.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('hello 参数缺失');
    final protocol = ProtocolRange.fromJson(json['protocol']);
    return HelloRequest(
      client: json['client'] as String? ?? 'unknown',
      protocol: protocol,
      capabilities: (json['capabilities'] as List?)?.cast<String>() ?? const [],
    );
  }
}

/// agent 答应握手时回的。
final class HelloResult {
  const HelloResult({
    required this.agent,
    required this.protocol,
    required this.version,
    required this.capabilities,
    required this.host,
    this.features = const {},
  });

  final String agent;
  final ProtocolRange protocol;

  /// 协商出来的版本（区间交集最大值）。
  final int version;

  final List<String> capabilities;
  final HostInfo host;

  /// 能力详情，形状由各能力自己定义。
  final Map<String, Object?> features;

  Map<String, Object?> toJson() => {
    'agent': agent,
    'protocol': protocol.toJson(),
    'version': version,
    'capabilities': capabilities,
    'host': host.toJson(),
    'features': features,
  };

  factory HelloResult.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('hello 结果缺失');
    return HelloResult(
      agent: json['agent'] as String? ?? 'unknown',
      protocol: ProtocolRange.fromJson(json['protocol']),
      version: (json['version'] as num?)?.toInt() ?? 0,
      capabilities: (json['capabilities'] as List?)?.cast<String>() ?? const [],
      host: HostInfo.fromJson(json['host']),
      features: (json['features'] as Map?)?.cast<String, Object?>() ?? const {},
    );
  }
}

/// 客户端校验 agent 的应答。版本无交集时抛 [HandshakeException]。
HelloResult negotiate(HelloRequest request, Map<String, Object?> response) {
  final result = HelloResult.fromJson(response);
  final version = request.protocol.negotiate(result.protocol);
  if (version == null) {
    throw HandshakeException(
      '协议版本无交集：客户端 ${request.protocol}，agent ${result.protocol}，请升级 agent',
      remote: response,
    );
  }
  return result;
}
