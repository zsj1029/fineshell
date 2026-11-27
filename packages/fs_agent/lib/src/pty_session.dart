/// 一个终端会话：进程 + 输出流 + 输入/改大小/发信号 + **流控**。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';

import 'pty.dart';

/// agent 侧的一个终端。
///
/// ## 流控
///
/// 终端输出是持续的、可能远快于网络。`cat` 一个大文件时，如果只是把
/// PTY 读到的数据往协议队列里塞，队列会无限增长——进程早就写完了，
/// 内存却一直涨到把 agent 撑死。
///
/// 做法（照 BaoCode 的水位，但确认在应用层）：
///
/// 1. 客户端每消费一块输出就发 `pty.ack {id, bytes}`；
/// 2. 本端记「已发出但未确认」的字节数；
/// 3. 超过 [highWatermark] 就 `pause()` 底层 PTY——进程随之阻塞在写上；
/// 4. 降到 [lowWatermark] 以下再 `resume()`。
///
/// 关键点是「暂停在源头」：不是读完再等，而是根本不去读。这样进程自己
/// 就被操作系统挡住，不需要我们缓存。
class PtySession {
  PtySession._(this.id, this._pty, this._stream);

  /// 超过这么多未确认输出就暂停读。
  static const highWatermark = 128 * 1024;

  /// 降到这么少再恢复。
  static const lowWatermark = 32 * 1024;

  final int id;
  final Pty _pty;
  final OutgoingStream _stream;

  bool _closed = false;

  /// 客户端开没开流控。没开（老客户端）就不暂停，只靠 TCP 背压。
  bool _flow = false;

  /// 已发出但客户端还没确认的字节数。
  int _unacked = 0;

  /// 当前是否被流控暂停。
  bool _paused = false;

  static Future<PtySession> open(
    int id,
    PtyLaunch launch,
    Streams streams, {
    bool flow = true,
  }) async {
    final pty = await startPty(launch);
    final stream = streams.open('pty');
    final session = PtySession._(id, pty, stream).._flow = flow;
    session._pump();
    return session;
  }

  int get pid => _pty.pid;

  /// 输出流的编号，随 `pty.open` 的结果告诉客户端。
  int get streamId => _stream.id;

  /// 是否开着流控。
  bool get flow => _flow;

  /// 已发出未确认的字节数（调试与测试用）。
  int get unacked => _unacked;

  void _pump() {
    _pty.output.listen(
      (data) {
        _stream.add(data);
        if (_flow) {
          _unacked += data.length;
          _checkWatermark();
        }
      },
      onDone: () async {
        final code = await _pty.exitCode;
        _stream.close();
        _closed = true;
        _exitCode.complete(code);
      },
      onError: (Object error, StackTrace stack) {
        _stream.close();
        if (!_exitCode.isCompleted) _exitCode.completeError(error);
      },
    );
  }

  /// 客户端说它消费了 [bytes] 字节。
  void ack(int bytes) {
    if (!_flow) return;
    _unacked = (_unacked - bytes).clamp(0, _unacked);
    // 只关心未确认量；累计值不影响判断。
    _checkWatermark();
  }

  void _checkWatermark() {
    if (_closed) return;
    if (!_paused && _unacked > highWatermark) {
      _paused = true;
      _pty.pause();
    } else if (_paused && _unacked <= lowWatermark) {
      _paused = false;
      _pty.resume();
    }
  }

  final Completer<int> _exitCode = Completer();

  Future<int> get exitCode => _exitCode.future;

  void write(Uint8List data) => _pty.write(data);

  /// 输入按 UTF-8 文本送进来。
  void writeText(String text) =>
      _pty.write(Uint8List.fromList(utf8.encode(text)));

  void resize(int columns, int rows) {
    if (columns > 0 && rows > 0) _pty.resize(columns, rows);
  }

  void kill(int signal) {
    if (_closed) return;
    // 结束前放开水位闸门：进程得能写出最后一句话，我们才看得到它退出。
    if (_paused) {
      _paused = false;
      _pty.resume();
    }
    _pty.kill(signal);
  }
}
