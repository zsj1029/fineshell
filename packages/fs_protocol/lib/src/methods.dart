/// 协议方法名与它们的参数/结果形状。
///
/// 方法名是稳定的字符串常量：老客户端打到新 agent、新客户端打到老 agent
/// 都要能对上。不认识的方法返回 `unsupported`，不断开连接。
library;

/// 进程与终端。
class Methods {
  const Methods._();

  // ---- 握手 ----
  static const hello = 'hello';

  /// 客户端要主动结束这个远端会话：`{}`。
  ///
  /// 守护进程收到后先答复，再关掉通道退出——不等宽限期。用户关掉应用、
  /// 切到别的主机时发它；网络断开不会发，走宽限期。
  static const sessionEnd = 'session.end';

  // ---- 命令执行（一次性，不带终端）----
  static const exec = 'exec';
  static const execKill = 'exec.kill';

  // ---- 伪终端 ----
  static const ptyOpen = 'pty.open';
  static const ptyWrite = 'pty.write';
  static const ptyResize = 'pty.resize';
  static const ptyKill = 'pty.kill';

  /// 确认已消费的终端输出字节数：`{id, bytes}`。
  ///
  /// 流控用：服务端未确认的输出超过水位（128 KiB）就暂停读 PTY，进程随之
  /// 阻塞在写上——而不是让它在内存里越堆越多。降到低水位（32 KiB）再恢复。
  static const ptyAck = 'pty.ack';

  // ---- 文件 ----
  static const fsList = 'fs.list';
  static const fsStat = 'fs.stat';
  static const fsRead = 'fs.read';
  static const fsWrite = 'fs.write';
  static const fsMkdir = 'fs.mkdir';
  static const fsRename = 'fs.rename';
  static const fsDelete = 'fs.delete';

  // ---- 分块读写（大文件用；小文件走 fs.read / fs.write 一次到位）----

  /// 开一条读流：`{path}` → `{streamId, size}`，数据以 stream/data 到达。
  static const fsReadStream = 'fs.readStream';

  /// 开一条写流：`{path, size?}` → `{streamId}`；随后用 fs.writeChunk 送数据。
  static const fsWriteStream = 'fs.writeStream';

  /// 往写流送一块：`{streamId, data}`。
  static const fsWriteChunk = 'fs.writeChunk';

  /// 结束写流：`{streamId}`，服务端 flush 并改名就位。
  static const fsCloseStream = 'fs.closeStream';

  /// 放弃写流：`{streamId}`，服务端删掉临时文件。
  ///
  /// 与 [fsCloseStream] 分开是必须的：中途失败时若走 close，服务端会把
  /// 半个文件改名就位——看起来传输成功，内容却是坏的。
  static const fsAbortStream = 'fs.abortStream';

  /// 递归遍历：`{path}` → 以 stream/data 逐条返回 `FileEntry` 的 JSON 行。
  ///
  /// 用于「上传整个目录」「统计目录大小」这类需要先知道全貌的操作。
  static const fsWalk = 'fs.walk';

  // ---- 监控 ----

  /// 列出采集器与它们在本机的可用性：`{}` → `{collectors: {...}}`。
  static const metricsCollectors = 'metrics.collectors';

  /// 开一条指标流：`{names: [...], intervalMs}` → `{streamId}`。
  ///
  /// 服务端按间隔把每轮结果作为一行 JSON 推到流里；客户端 `stream/cancel`
  /// 即停止。指标不适合用请求-答复：它是持续的，而且丢一轮不致命。
  static const metricsSubscribe = 'metrics.subscribe';

  /// 进程列表：`{sort: 'cpu'|'mem', limit}` → `{processes: [...]}`。
  ///
  /// 单独一个方法而不是塞进采集器：进程表每行有用户名、命令行这些
  /// 字符串，而采集器的 [Sample] 只有数字。
  static const processList = 'process.list';

  /// 单个进程的详情：`{pid}` → `{pid, cmdline, cwd, exe, environ, environUnavailable}`。
  static const processDetail = 'process.detail';

  /// shell 的历史命令：`{}` → `{shell, path, commands: [String], unsupported?}`。
  ///
  /// 直接读 `~/.bash_history` / `~/.zsh_history`，不用 `history` 内建：
  /// 内建只在交互 shell 里有（我们走 `sh -c`），而且受 HISTSIZE 截断。
  /// **只给命令、不给时间**：时间戳要远端预先配 `HISTTIMEFORMAT` 才有，
  /// 且补不回已写的记录。
  static const historyList = 'history.list';

  /// 网络页：`{}` → `{listeners: [...], connections: [...]}`（数据来自 `ss`）。
  static const netListen = 'net.listen';

  // ---- 流（二进制帧的结束通知；开启随请求结果）----
  static const streamEnded = 'stream.ended';
}

/// `pty.open` 的结果。
///
/// 终端输出走一条由 agent 开的流，编号在 [streamId]；终端里的输入用
/// `pty.write` 请求，内容按 base64 放在 JSON 里（输入很小，不值得为它
/// 再编一个方向位）。
class PtyOpenResult {
  const PtyOpenResult({
    required this.sessionId,
    required this.streamId,
    required this.pid,
    required this.shell,
  });

  /// 会话编号，`pty.write` / `pty.resize` / `pty.kill` 都用它。
  final int sessionId;

  /// agent 为终端输出开的流的编号。
  final int streamId;

  final int pid;

  /// 实际运行的 shell 的可执行文件（用于在标签上显示）。
  final String shell;

  Map<String, Object?> toJson() => {
    'sessionId': sessionId,
    'streamId': streamId,
    'pid': pid,
    'shell': shell,
  };

  factory PtyOpenResult.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('pty.open 结果缺失');
    return PtyOpenResult(
      sessionId: (json['sessionId'] as num).toInt(),
      streamId: (json['streamId'] as num).toInt(),
      pid: (json['pid'] as num).toInt(),
      shell: json['shell'] as String? ?? '',
    );
  }
}

/// `exec` 的结果。
class ExecResult {
  const ExecResult({
    required this.exitCode,
    this.stdout = '',
    this.stderr = '',
    this.truncated = false,
  });

  final int exitCode;
  final String stdout;
  final String stderr;

  /// 输出超过上限被截断。
  final bool truncated;

  Map<String, Object?> toJson() => {
    'exitCode': exitCode,
    'stdout': stdout,
    'stderr': stderr,
    'truncated': truncated,
  };

  factory ExecResult.fromJson(Object? json) {
    if (json is! Map) throw const FormatException('exec 结果缺失');
    return ExecResult(
      exitCode: (json['exitCode'] as num?)?.toInt() ?? -1,
      stdout: json['stdout'] as String? ?? '',
      stderr: json['stderr'] as String? ?? '',
      truncated: json['truncated'] as bool? ?? false,
    );
  }
}
