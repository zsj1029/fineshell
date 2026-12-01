/// 把 agent 的方法接上一条通道。
///
/// 传输无关：给一个 [ChannelLink]（ssh 的 stdin/stdout、socket，或内存管道），
/// 这一层负责建通道、建 RPC、接方法表。
library;

import 'dart:async';

import 'package:fs_protocol/fs_protocol.dart';

import 'session.dart';

/// agent 端：从通道读，按方法表执行。
class AgentHost {
  AgentHost({required ChannelLink link, String agentVersion = '0.4.5'}) {
    channel = ResumableChannel();
    peer = RpcPeer(channel.messages, channel.send);
    session = AgentSession(
      peer: peer,
      agentVersion: agentVersion,
      isLinked: () => channel.linked,
    );
    _attached = channel.attach(link);
    unawaited(peer.done.then((_) => session.shutdown()));
  }

  late final ResumableChannel channel;
  late final RpcPeer peer;
  late final AgentSession session;

  Future<void>? _attached;

  /// 通道挂上后完成（断开时也完成）。
  Future<void> get attached => _attached ?? Future.value();

  Streams get streams => session.streams;

  Future<void> shutdown() async {
    await session.shutdown();
    channel.close();
    peer.close();
  }
}
