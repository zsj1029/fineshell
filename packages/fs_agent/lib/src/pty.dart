/// 伪终端：起一个进程，给它一个终端，转发它的输出，接受输入与窗口大小。
///
/// 接口刻意小。实现按平台分开：
///
/// - [WindowsPty]：ConPTY，用引入的 `package:bao_conpty`（MIT）。
/// - [PosixPty]：`posix_openpt` + `posix_spawn`，只用 libc，不需要编译
///   原生库，所以 agent 能 `dart compile exe` 成单个文件。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'pty_posix.dart';
import 'pty_windows.dart';

/// 一个跑在伪终端上的进程。
abstract interface class Pty {
  int get pid;

  /// 终端给出的字节。进程退出且最后一段读完时关闭。
  Stream<Uint8List> get output;

  /// 进程的退出码；被信号结束时是 128 + 信号号。
  Future<int> get exitCode;

  /// 把 [data] 当作键盘输入送进终端。
  void write(Uint8List data);

  /// 改窗口大小；进程会收到 SIGWINCH。
  void resize(int columns, int rows);

  /// 停止读取输出（流控）：终端缓冲填满后进程随之等待。
  void pause();

  /// [pause] 之后恢复读取。
  void resume();

  /// 发信号给进程、它的进程组和终端的前台作业。Windows 上结束进程。
  /// 信号号用 POSIX 的：1 HUP、2 INT、15 TERM、9 KILL。
  void kill([int signal = 1]);
}

/// 启动失败。
class PtyException implements Exception {
  const PtyException(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message: $detail';
}

/// 一次启动请求。
class PtyLaunch {
  const PtyLaunch({
    required this.executable,
    this.arguments = const [],
    required this.workingDirectory,
    this.environment,
    this.columns = 80,
    this.rows = 24,
  });

  /// 路径，或在 `PATH` 里查找的名字。
  final String executable;
  final List<String> arguments;
  final String workingDirectory;

  /// 进程的完整环境；null 表示用 agent 自己的。
  final Map<String, String>? environment;

  final int columns;
  final int rows;
}

/// 按平台起一个进程。
Future<Pty> startPty(PtyLaunch launch) {
  if (Platform.isWindows) return WindowsPty.start(launch);
  return PosixPty.start(launch);
}

/// 本机是否支持伪终端。
bool get ptySupported =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;
