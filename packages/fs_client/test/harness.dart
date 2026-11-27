/// 测试用的内存传输：两端直接对接，不经过任何真实 IO。
///
/// 走的是和生产一样的代码路径（[ResumableChannel] → [RpcPeer]），只是
/// 字节不落地。断线由 [LinkedPair.drop] 模拟。
library;

import 'dart:async';
import 'dart:convert';

import 'package:fs_agent/fs_agent.dart';
import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

/// 两端连着的一对。
class LinkedPair {
  LinkedPair() {
    // 两端的写函数都要指向对方，而对方在构造之后才存在：
    // 先用缓冲接住，接好后再按顺序投递。
    final toClient = <String>[];
    final toAgent = <String>[];
    var ready = false;

    final clientIn = StreamController<List<int>>();
    final agentLines = StreamController<String>();

    client = AgentClient(
      ChannelLink(
        input: clientIn.stream,
        write: (bytes) {
          final text = utf8.decode(bytes, allowMalformed: true);
          if (text.isEmpty) return;
          if (ready) {
            agentLines.add(text);
          } else {
            toAgent.add(text);
          }
        },
        close: () {},
      ),
    );

    agent = AgentHost(
      link: ChannelLink(
        input: agentLines.stream.map(utf8.encode),
        write: (bytes) {
          final text = utf8.decode(bytes, allowMalformed: true);
          if (text.isEmpty) return;
          if (ready) {
            clientIn.add(bytes);
          } else {
            toClient.add(text);
          }
        },
        close: () {},
      ),
    );
    ready = true;
    for (final line in toClient) {
      clientIn.add(utf8.encode(line));
    }
    for (final line in toAgent) {
      agentLines.add(line);
    }
    _clientIn = clientIn;
    _agentLines = agentLines;
  }

  late final AgentClient client;
  late final AgentHost agent;

  late final StreamController<List<int>> _clientIn;
  late final StreamController<String> _agentLines;

  /// 模拟连接断开：两端都断（真实断线时两边都会看到）。
  void drop() {
    agent.channel.detach();
    client.channel.close();
    unawaited(_agentLines.close());
    unawaited(_clientIn.close());
  }
}
