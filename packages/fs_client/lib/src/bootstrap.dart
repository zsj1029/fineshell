/// 远端 agent 的部署：探测平台、缺失时从 stdin 上传、然后在同一条 ssh
/// 连接上 exec 会话桥。
///
/// ## 为什么放在一条 ssh 里
///
/// 探测、上传、启动如果各开一条 ssh，用户要认证三次（密码、一次性验证
/// 码、跳板机尤其明显）。这里照 BaoCode 的做法，把三件事写进同一个远端
/// `sh` 脚本：脚本先打印探测结果，缺 agent 时就着同一条 stdin 读二进制，
/// 装好之后直接 `exec` 桥——认证只发生一次，也没有 scp 依赖。
///
/// ## 和协议的关系
///
/// 脚本在上传完成前打印的是**普通行**（`FS-*`），上传完成后 `exec` 的桥
/// 才开始写协议行（`H<n>`）。本模块只把前者读掉，把之后的所有字节原样
/// 交给 [AgentClient]；中间的分界就是 [BootstrapResult.input]。
///
/// 协议本身是行协议（`H` / `A` / `:json`），所以按行缓冲再交还不会破坏
/// 数据；尚未换行的尾巴也原样转交。
///
/// 移植自 BaoCode `packages/bao_remote/lib/src/client/ssh_launcher.dart`
/// 的 `bootstrapCommand` / `_BootstrapStream`（MIT，作者已确认
/// `packages/` 下均可按 MIT 使用，登记见 VENDOR.md）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 应用携带的 agent 构建。
abstract interface class AgentBinaries {
  /// 构建标识。远端放在 `.finalshell/agent/<version>/fs-agent`：换版本
  /// 就是换目录，不需要校验和或清单。
  String get version;

  /// [platform]（`linux-x64`、`darwin-arm64`…）对应的可执行文件；
  /// 这个应用没有该平台的构建时返回 null。
  Future<List<int>?> read(String platform);
}

/// 一次拨号里的字节通道：ssh 的 stdin/stdout，测试里是内存管道。
class BootstrapIo {
  const BootstrapIo({required this.input, required this.write, this.flush});

  /// 远端 stdout。
  final Stream<List<int>> input;

  /// 写远端 stdin。
  final void Function(List<int> bytes) write;

  /// 把 stdin 的缓冲推出去（`Process.stdin.flush`）。上传前必须等它，
  /// 否则远端 `read` 可能等不到那一行。
  final Future<void> Function()? flush;
}

/// 拨号结果。
class BootstrapResult {
  const BootstrapResult({
    required this.input,
    required this.platform,
    required this.uploaded,
  });

  /// 探测阶段之后剩下的字节：桥的协议行，交给 [AgentClient]。
  final Stream<List<int>> input;

  /// 远端平台名（`linux-x64`）。
  final String platform;

  /// 这一次是否上传了 agent。
  final bool uploaded;
}

/// 部署失败（平台不支持、没有对应构建、远端没有 `head -c`、超时…）。
class AgentBootstrapException implements Exception {
  const AgentBootstrapException(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message\n$detail';
}

/// 探测 + 上传 + 启动。
class AgentBootstrap {
  AgentBootstrap({
    required this.binaries,
    this.grace = const Duration(hours: 3),
  });

  final AgentBinaries binaries;

  /// 会话在断线后保留多久，传给守护进程。
  final Duration grace;

  /// 远端 agent 的目录与路径（相对家目录；ssh 的非交互命令从家目录开始）。
  static String folder(String version) => '.finalshell/agent/$version';
  static String path(String version) => '${folder(version)}/fs-agent';

  /// `uname -s` / `uname -m` 对应的构建名；不支持的平台返回 null。
  static String? platformOf(String system, String machine) {
    final os = switch (system) {
      'Linux' => 'linux',
      'Darwin' => 'darwin',
      _ => null,
    };
    final arch = switch (machine.toLowerCase()) {
      'x86_64' || 'amd64' => 'x64',
      'aarch64' || 'arm64' => 'arm64',
      _ => null,
    };
    if (os == null || arch == null) return null;
    return '$os-$arch';
  }

  /// 直接运行一个已知路径的 agent（不探测、不上传）。开发调试与自检用。
  ///
  /// 返回的是**一段远端 shell 命令**：ssh 会把命令拼给登录 shell，所以
  /// 调用方必须把它作为**单个 argv** 传过去。
  static String directCommand({
    required String agentPath,
    required String sessionId,
    required bool resume,
    Duration? grace,
  }) => [
    agentPath,
    '--session',
    sessionId,
    if (resume) '--resume',
    if (grace != null) ...['--grace', '${grace.inSeconds}'],
  ].join(' ');

  /// 初始拨号的远端命令：`sh -c '<body>'`。
  ///
  /// 作为单个 argv 交给 ssh。脚本里没有单引号、反斜杠、`!` 和换行，
  /// 各种登录 shell（sh/bash/zsh/fish/csh）都会原样把它交给 `sh -c`。
  String command({
    required String sessionId,
    required bool resume,
    String? cleanupId,
    String? nonce,
  }) {
    final version = binaries.version;
    final directory = folder(version);
    final agent = path(version);
    final temporary = '$directory/.upload-${nonce ?? _nonce()}';
    final session = directCommand(
      agentPath: agent,
      sessionId: sessionId,
      resume: resume,
      grace: grace,
    );

    final body = <String>[
      r's=$(uname -s); m=$(uname -m)',
      r'echo "FS-PROBE $s $m"',
      // 清理上一次连接可能留下的守护进程（应用被强杀时 session.end 没送到）。
      // 用变量拼模式，避免 pkill 匹配到本脚本自己的命令行。
      if (cleanupId != null)
        "oid='$cleanupId'; pkill -f -- \"--daemon \$oid\" >/dev/null 2>&1 "
            '|| true; rm -f ".finalshell/run/\$oid" '
            '".finalshell/run/\$oid.log"',
      'if [ -x $agent ]; then echo FS-PRESENT; exec $session; fi',
      r'if command -v gzip >/dev/null 2>&1; then echo FS-GZIP; fi',
      r'if echo x | head -c 1 >/dev/null 2>&1; then echo FS-HEADC; fi',
      r'echo FS-NEED',
      r'read -r mode size || exit 1',
      r'case "$mode" in gz|raw) ;; *) exit 0;; esac',
      'mkdir -p $directory || exit 1',
      r'echo FS-SEND',
      'if [ "\$mode" = gz ]; then head -c "\$size" | gzip -dc > $temporary '
          '|| exit 1; else head -c "\$size" > $temporary || exit 1; fi',
      'chmod 755 $temporary && mv -f $temporary $agent || exit 1',
      r'echo FS-READY',
      'exec $session',
    ].join('; ');
    return "sh -c '$body'";
  }

  /// 跑完探测/上传，返回桥的字节流。
  ///
  /// [timeout] 是每一步的上限；上传大文件时由调用方按网络情况调整。
  Future<BootstrapResult> run({
    required BootstrapIo io,
    required String sessionId,
    required bool resume,
    Duration timeout = const Duration(minutes: 5),
    void Function(String status)? onStatus,
  }) async {
    final stream = _BootstrapStream(io.input);
    final seen = <String>[];
    String? system;
    String? machine;
    String? state;
    var gzip = false;
    var headC = false;

    try {
      while (state == null) {
        final line = await _line(stream, timeout);
        if (line == null) break;
        seen.add(line);
        if (line.startsWith('FS-PROBE ')) {
          final parts = line.split(' ');
          if (parts.length >= 3) {
            system = parts[1];
            machine = parts[2];
          }
        } else if (line == 'FS-GZIP') {
          gzip = true;
        } else if (line == 'FS-HEADC') {
          headC = true;
        } else if (line == 'FS-PRESENT' || line == 'FS-NEED') {
          state = line;
        }
        // 其余是登录脚本的杂音（motd、.bashrc 的 echo），忽略。
      }

      final platform = system == null || machine == null
          ? null
          : platformOf(system, machine);
      if (platform == null) {
        throw AgentBootstrapException(
          '远端没有给出可识别的平台',
          detail: seen.isEmpty ? null : seen.join('\n'),
        );
      }
      if (state == 'FS-PRESENT') {
        stream.handoff();
        return BootstrapResult(
          input: stream.rest,
          platform: platform,
          uploaded: false,
        );
      }
      if (state != 'FS-NEED') {
        throw AgentBootstrapException(
          '远端没有启动 agent',
          detail: seen.isEmpty ? null : seen.join('\n'),
        );
      }

      final binary = await binaries.read(platform);
      if (binary == null) {
        throw AgentBootstrapException(
          '这个应用没有 $platform 的 agent 构建',
        );
      }
      if (!headC) {
        throw const AgentBootstrapException(
          '远端缺少 head -c，无法上传 agent',
        );
      }

      onStatus?.call('正在上传 agent（$platform）');
      // 压缩能省一半以上；gzip 只是 shell 工具，不装也能走 raw。
      final payload = gzip ? GZipCodec(level: 6).encode(binary) : binary;
      _write(io, utf8.encode('${gzip ? 'gz' : 'raw'} ${payload.length}\n'));
      await io.flush?.call();
      if (!await _waitFor(stream, 'FS-SEND', timeout)) {
        throw AgentBootstrapException(
          '上传没有开始',
          detail: seen.join('\n'),
        );
      }
      _write(io, payload);
      await io.flush?.call();
      if (!await _waitFor(stream, 'FS-READY', timeout)) {
        throw AgentBootstrapException(
          'agent 上传后没有启动',
          detail: seen.join('\n'),
        );
      }

      stream.handoff();
      return BootstrapResult(
        input: stream.rest,
        platform: platform,
        uploaded: true,
      );
    } on Object {
      // 失败时调用方会杀掉 ssh；这里先把读端收掉，避免继续堆积。
      await stream.cancel();
      rethrow;
    }
  }

  static void _write(BootstrapIo io, List<int> bytes) {
    try {
      io.write(bytes);
    } on Object catch (error) {
      throw AgentBootstrapException('写 ssh 的 stdin 失败：$error');
    }
  }

  static Future<String?> _line(
    _BootstrapStream stream,
    Duration timeout,
  ) => stream.nextLine().timeout(timeout, onTimeout: () => null);

  static Future<bool> _waitFor(
    _BootstrapStream stream,
    String token,
    Duration timeout,
  ) async {
    while (true) {
      final line = await _line(stream, timeout);
      if (line == null) return false;
      if (line == token) return true;
      // 中间出现的杂音忽略。
    }
  }

  static String _nonce() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 8; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }
}

/// 把 stdout 按行切成探测行，之后把剩下的字节原样交出去。
///
/// 移植自 BaoCode 的 `_BootstrapStream`（MIT）：`handoff()` 之前按行缓冲，
/// 之后（包括已经缓冲的行与未换行的尾巴）全部当作协议字节转发。
class _BootstrapStream {
  _BootstrapStream(Stream<List<int>> source) {
    _subscription = source.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: true,
    );
  }

  late final StreamSubscription<List<int>> _subscription;
  final List<String> _lines = [];
  final BytesBuilder _partial = BytesBuilder(copy: false);
  final StreamController<List<int>> _rest = StreamController();
  Completer<String?>? _waiting;
  bool _handedOff = false;
  bool _done = false;
  Object? _error;

  Stream<List<int>> get rest => _rest.stream;

  Future<String?> nextLine() {
    if (_lines.isNotEmpty) return Future.value(_lines.removeAt(0));
    if (_done) return Future.value(null);
    return (_waiting ??= Completer<String?>()).future;
  }

  void handoff() {
    if (_handedOff) return;
    _handedOff = true;
    for (final line in _lines) {
      _rest.add(utf8.encode('$line\n'));
    }
    _lines.clear();
    if (_partial.isNotEmpty) _rest.add(_partial.takeBytes());
    if (_done) {
      if (_error case final error?) _rest.addError(error);
      unawaited(_rest.close());
    }
  }

  void _onData(List<int> data) {
    if (_handedOff) {
      _rest.add(data);
      return;
    }
    var start = 0;
    for (var i = 0; i < data.length; i++) {
      if (data[i] != 0x0A) continue;
      final Uint8List raw;
      if (_partial.isEmpty) {
        raw = Uint8List.sublistView(
          data is Uint8List ? data : Uint8List.fromList(data),
          start,
          i,
        );
      } else {
        _partial.add(data.sublist(start, i));
        raw = _partial.takeBytes();
      }
      start = i + 1;
      var line = utf8.decode(raw, allowMalformed: true);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      final waiting = _waiting;
      if (waiting != null) {
        _waiting = null;
        waiting.complete(line);
      } else {
        _lines.add(line);
      }
      if (_handedOff) {
        if (start < data.length) _rest.add(data.sublist(start));
        return;
      }
    }
    if (start < data.length) _partial.add(data.sublist(start));
  }

  void _onError(Object error) {
    _error = error;
    _done = true;
    if (_handedOff) {
      _rest.addError(error);
      unawaited(_rest.close());
    } else if (_waiting case final waiting?) {
      _waiting = null;
      waiting.complete(null);
    }
  }

  void _onDone() {
    _done = true;
    if (_handedOff) {
      unawaited(_rest.close());
      return;
    }
    if (_partial.isNotEmpty) {
      var line = utf8.decode(_partial.takeBytes(), allowMalformed: true);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
      final waiting = _waiting;
      if (waiting != null) {
        _waiting = null;
        waiting.complete(line);
      } else {
        _lines.add(line);
      }
    }
    if (_waiting case final waiting?) {
      _waiting = null;
      waiting.complete(null);
    }
  }

  Future<void> cancel() async {
    await _subscription.cancel();
    if (!_rest.isClosed) unawaited(_rest.close());
  }
}