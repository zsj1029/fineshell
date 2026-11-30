/// 能在传输之下存活的通道：连接断了又接回来，消息不丢、不重、不乱序。
///
/// 移植自 BaoCode 的 `resumable_channel.dart`（MIT）。保留它的协议与语义，
/// 去掉与它应用相关的部分。
///
/// ## 协议
///
/// 一行一条消息，端口与行之间用文本：
///
/// ```text
/// H<n>     握手：我已经收到你 n 条
/// :<text>  一条消息
/// A<n>     确认：我已经收到你 n 条（兼心跳）
/// ```
///
/// 双方各自计数，只重发对方还没收到的。一条被断线截断的行永远不会被
/// 当成消息——因为只有见到换行才算一行。
///
/// ## 为什么不二进制
///
/// 行协议 + base64 比二进制帧简单得多，而且天然解决了一个棘手问题：
/// **握手之前的任何行都被忽略**。登录 shell 的 `/etc/motd`、`.bashrc` 里
/// 的 `echo`，都会在真正的协议数据到达之前混进 stdout；二进制帧方案里
/// 这会让解析器错位，行协议里它们只是「不认识的行」，直接扔掉。
///
/// base64 的 33% 开销换来的是：协议可用肉眼读、可手动调试（`ssh host
/// -- agent` 然后手敲一行试试）、任何文本工具都能查看。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

/// 通道之下的一次传输：ssh 的 stdin/stdout，或一个 socket。
class ChannelLink {
  ChannelLink({
    required this.input,
    required this.write,
    required this.close,
    this.patient,
  });

  final Stream<List<int>> input;
  final void Function(List<int> bytes) write;
  final void Function() close;

  /// 为真时静默不会结束它：用户正在被要求登录之类。
  final bool Function()? patient;
}

/// 通道为什么永久结束。
enum ChannelEnd {
  /// 主动 [ResumableChannel.close]。
  closed,

  /// 对端已经没有这个会话了（宽限期过了，或它被结束）。
  gone,

  /// 两边对「对方收到了多少」认识不一致：不是同一个会话。
  mismatch,

  /// 未连接期间攒的消息超过上限。
  overflow,
}

class ResumableChannel {
  ResumableChannel({
    this.heartbeat = const Duration(seconds: 5),
    this.silence = const Duration(seconds: 30),
    this.maxUnlinked = 32 << 20,
  });

  /// 多久确认一次（兼心跳）。
  final Duration heartbeat;

  /// 多久没听到任何字节就算连接已死。
  ///
  /// 这个值要小于 TCP 的探活时间：Wi-Fi 掉了但没收到 RST 时，TCP 可能在
  /// 几分钟里都不报错，而用户早就觉得卡了。
  final Duration silence;

  /// 未连接期间最多攒多少字符；超过就结束（[ChannelEnd.overflow]）。
  final int maxUnlinked;

  /// bridge 用来告诉客户端「没有会话可接回」的那一行。
  static const goneLine = 'FS-GONE';

  /// 除了 [heartbeat]，每这么多条也确认一次。
  static const _ackEvery = 64;

  final StreamController<String> _messages = StreamController();
  final StreamController<bool> _links = StreamController.broadcast();
  final Completer<ChannelEnd> _ended = Completer();

  final Queue<String> _unacked = Queue();
  int _unackedLength = 0;

  /// 我们发出去的，对端已经收到多少。
  int _acked = 0;
  int get _sent => _acked + _unacked.length;

  /// 对端发来的我们收了多少，以及这个数字是否已经告诉过对端。
  int _received = 0;
  int _ackedReceived = 0;

  _Link? _link;

  /// 对端的消息，按序各一次；通道结束时关闭。单订阅。
  Stream<String> get messages => _messages.stream;

  /// 是否有一个已握手的连接。
  bool get linked => _link?.live ?? false;

  /// [linked] 的变化。
  Stream<bool> get linkChanges => _links.stream;

  /// 永久结束时完成，带回原因。
  Future<ChannelEnd> get ended => _ended.future;

  bool get isClosed => _ended.isCompleted;

  /// 已收到对端多少条。
  int get received => _received;

  /// 发一条消息（一行，不能含换行）。连着就现在发，没连着就等连上再发。
  void send(String message) {
    if (isClosed) return;
    _unacked.add(message);
    _unackedLength += message.length;
    final link = _link;
    if (link != null && link.live) {
      // 序号 = 已确认数 + 在队列里的位置。
      link.writeMessage(_acked + _unacked.length - 1, message);
    } else {
      _checkOverflow();
    }
  }

  /// 用 [link] 接着跑，替换掉之前那个。返回的 Future 在它消失时完成
  /// （断了、静默超时、被替换，或通道结束）。
  Future<void> attach(ChannelLink link) {
    if (isClosed) {
      link.close();
      return Future.value();
    }
    _drop();
    final attached = _Link(this, link);
    _link = attached;
    attached.start();
    return attached.gone.future;
  }

  /// 用 [link] 接着跑，等它完成握手（收到对端的 `H`）再返回。
  ///
  /// 和 [attach] 不同：返回的 Future 在**连上**时完成，而不是在链路消失
  /// 时。重连时等这个；链路在握手前断了会以 [StateError] 结束，调用方
  /// 可以据此安排下一次重试。
  Future<void> attachAndWait(ChannelLink link) {
    if (isClosed) {
      link.close();
      return Future<void>.error(StateError('通道已结束'));
    }
    final ready = Completer<void>();
    // 先订阅再 attach：广播流会丢掉订阅之前的事件。
    final changes = _links.stream.listen(
      (up) {
        if (up && !ready.isCompleted) ready.complete();
      },
      onDone: () {
        if (!ready.isCompleted) {
          ready.completeError(StateError('通道在链路握手前结束'));
        }
      },
    );
    final gone = attach(link);
    // 测试里用同步流时，握手可能在 attach() 里就完成了，之后不会再有
    // true 事件；补一次检查。
    if (linked && !ready.isCompleted) ready.complete();
    unawaited(gone.then((_) {
      if (!ready.isCompleted) {
        ready.completeError(StateError('链路在握手前断开'));
      }
    }));
    return ready.future.whenComplete(() => changes.cancel());
  }

  /// 丢掉当前连接，视同断线：下一个 [attach] 接着跑。
  void detach() => _drop();

  /// 永久结束。
  void close() => _end(ChannelEnd.closed);

  void _drop([_Link? only]) {
    final link = _link;
    if (link == null || (only != null && !identical(link, only))) return;
    _link = null;
    final wasLive = link.live;
    link.stop();
    if (wasLive && !_links.isClosed) _links.add(false);
    _checkOverflow();
  }

  void _checkOverflow() {
    if (!linked && _unackedLength > maxUnlinked) _end(ChannelEnd.overflow);
  }

  void _end(ChannelEnd why) {
    if (isClosed) return;
    _ended.complete(why);
    _drop();
    _unacked.clear();
    _unackedLength = 0;
    unawaited(_messages.close());
    unawaited(_links.close());
  }

  /// 对端已经收到我们 [count] 条：把已确认的放掉。不可能的计数返回 false。
  bool _ackTo(int count) {
    if (count < _acked || count > _sent) return false;
    while (_acked < count) {
      _unackedLength -= _unacked.removeFirst().length;
      _acked++;
    }
    return true;
  }

  void _receive(_Link link, String line) {
    if (line.isEmpty) return;
    if (!link.live) {
      if (line == goneLine) {
        _end(ChannelEnd.gone);
      } else if (line.startsWith('H')) {
        final count = int.tryParse(line.substring(1));
        if (count != null) {
          // 对端说它收到了我们 count 条。它也可能比我们记的多——
          // 那说明我们这边的计数被重置过，但内容它确实有。
          if (!_ackTo(count)) {
            _end(ChannelEnd.mismatch);
            return;
          }
          link.live = true;
          // 重放：序号从已确认的那个开始往后数。
          final queued = [..._unacked];
          for (var i = 0; i < queued.length; i++) {
            link.writeMessage(_acked + i, queued[i]);
          }
          if (!_links.isClosed) _links.add(true);
          // 对端承认得比我们记的多：本端计数落后了（不该发生，但
          // 保守处理——对齐上去，免得它反复重发我们已经有的）。
          if (count > _received) {
            _received = count;
            _ackedReceived = count;
          }
        }
      }
      // 其余是 shell 启动脚本在 bridge 开始之前打印的东西（motd、
      // .bashrc 里的 echo），丢掉即可。
      return;
    }
    switch (line[0]) {
      case ':':
        // **幂等**：重连后对端会重发我们还没确认的那些，已经被当成新
        // 消息投递一遍的不能再投一次——否则一条 `rm -rf` 会执行两遍。
        // 用序号判断：只接受 `seq == _received` 的那条。
        final seq = _parseSeq(line);
        if (seq == null) {
          _end(ChannelEnd.mismatch);
          return;
        }
        if (seq < _received) return; // 已经处理过，丢掉
        if (seq > _received) {
          // 中间缺了一条：不能跳过去投递，否则顺序就乱了。
          // 让对端重发（它会在心跳时重发未确认的）。
          _drop(link);
          return;
        }
        _received++;
        // 取 `|` 之后的正文；`:` 与 `|` 之间的序号已经用掉了。
        _messages.add(line.substring(line.indexOf('|') + 1));
        if (_received - _ackedReceived >= _ackEvery) link.writeAck();
      case 'A':
        final count = int.tryParse(line.substring(1));
        if (count == null || !_ackTo(count)) _drop(link);
    }
  }

  /// 从 `:<seq>|<text>` 里取出序号。
  static int? _parseSeq(String line) {
    final bar = line.indexOf('|');
    if (bar < 2) return null;
    return int.tryParse(line.substring(1, bar));
  }
}

class _Link {
  _Link(this._channel, this._link);

  final ResumableChannel _channel;
  final ChannelLink _link;
  final Completer<void> gone = Completer<void>();
  final Stopwatch _heard = Stopwatch();
  StreamSubscription<List<int>>? _subscription;
  Timer? _timer;
  BytesBuilder _partial = BytesBuilder(copy: false);
  bool live = false;
  bool _stopped = false;

  void start() {
    _heard.start();
    _subscription = _link.input.listen(
      _bytes,
      onDone: () => _channel._drop(this),
      onError: (Object _) => _channel._drop(this),
      cancelOnError: true,
    );
    _write('H${_channel._received}\n');
    _timer = Timer.periodic(_channel.heartbeat, (_) => _tick());
  }

  void _tick() {
    if (_heard.elapsed > _channel.silence &&
        !(_link.patient?.call() ?? false)) {
      _channel._drop(this);
      return;
    }
    if (live) writeAck();
  }

  void _bytes(List<int> data) {
    _heard.reset();
    var start = 0;
    for (var i = 0; i < data.length; i++) {
      if (data[i] != 0x0A) continue;
      final Uint8List line;
      if (_partial.isEmpty) {
        line = Uint8List.sublistView(
          data is Uint8List ? data : Uint8List.fromList(data),
          start,
          i,
        );
      } else {
        _partial.add(data.sublist(start, i));
        line = _partial.takeBytes();
      }
      start = i + 1;
      _channel._receive(this, utf8.decode(line, allowMalformed: true));
      if (_stopped) return;
    }
    // 最后一个换行之后的内容：下一行的开头，留到它换行再算——
    // 如果连接先断了，它永远不会被当成一条消息。
    if (start < data.length) _partial.add(data.sublist(start));
  }

  /// 写一条消息：`:<seq>|<text>`。
  ///
  /// 带上序号是**必需**的，不是冗余：重连后未确认的消息会重发，没有序号
  /// 就没法判断「这条我是不是已经处理过」。对 `rm -rf`、`fs.write` 这类
  /// 不幂等的操作，重复投递是灾难。
  void writeMessage(int seq, String message) {
    _write(':$seq|');
    _write(message);
    _write('\n');
  }

  void writeAck() {
    _channel._ackedReceived = _channel._received;
    _write('A${_channel._received}\n');
  }

  void _write(String text) {
    if (_stopped) return;
    try {
      _link.write(utf8.encode(text));
    } on Object {
      _channel._drop(this);
    }
  }

  void stop() {
    if (_stopped) return;
    _stopped = true;
    _timer?.cancel();
    unawaited(_subscription?.cancel());
    _partial = BytesBuilder(copy: false);
    try {
      _link.close();
    } on Object {
      // 已经没了。
    }
    gone.complete();
  }
}
