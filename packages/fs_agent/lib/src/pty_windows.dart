/// Windows：ConPTY，通过引入的 `package:bao_conpty`（MIT）实现。
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bao_conpty/bao_conpty.dart' as conpty;

import 'pty.dart';

final class WindowsPty implements Pty {
  WindowsPty._(this._inner);

  final conpty.Pty _inner;

  static Future<Pty> start(PtyLaunch launch) async {
    final environment = launch.environment ?? Platform.environment;
    final inner = await conpty.WindowsPty.start(
      conpty.PtyLaunch(
        executable: launch.executable,
        arguments: launch.arguments,
        workingDirectory: launch.workingDirectory,
        environment: environment,
        columns: launch.columns,
        rows: launch.rows,
      ),
      environment,
    );
    return WindowsPty._(inner);
  }

  @override
  int get pid => _inner.pid;

  @override
  Stream<Uint8List> get output => _inner.output;

  @override
  Future<int> get exitCode => _inner.exitCode;

  @override
  void write(Uint8List data) => _inner.write(data);

  @override
  void resize(int columns, int rows) => _inner.resize(columns, rows);

  @override
  void pause() => _inner.pause();

  @override
  void resume() => _inner.resume();

  @override
  void kill([int signal = 1]) => _inner.kill(_signalOf(signal));

  /// POSIX 信号号 → bao_conpty 的枚举。Windows 上没有信号，任何一个都只是
  /// 结束进程；这里保持映射，方便上层用同一套号码。
  static conpty.PtySignal _signalOf(int signal) => switch (signal) {
    2 => conpty.PtySignal.interrupt,
    3 => conpty.PtySignal.quit,
    9 => conpty.PtySignal.kill,
    15 => conpty.PtySignal.terminate,
    _ => conpty.PtySignal.hangup,
  };
}
