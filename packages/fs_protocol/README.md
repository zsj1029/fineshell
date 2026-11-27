# fs_protocol

FinalShell 客户端与 agent 之间的线协议：分帧、续传通道、RPC、版本与能力协商。

纯 Dart，不依赖 Flutter（agent 要用 `dart compile exe` 编成单文件）。

## 分层

```text
传输层（ssh 子进程 / 内存管道 / 未来的 QUIC 数据报）
  │  字节
  ▼
FrameReader        字节 → Frame（处理任意切分）
  │
  ▼
ResumableChannel   Frame → 有序消息，断线重放，捎带确认
  │
  ▼
RpcPeer            消息 → 请求/响应/事件/二进制流
```

## 用法

```dart
final link = ProtocolLink(
  write: (frame) => process.stdin.add(frame),   // 写进 ssh 的 stdin
  handlers: {'hello': (params) => handleHello(params)},
  onEvent: (method, params) => ...,
  onBinary: (body) => ...,
);
link.establish();                                // 连接建立后立刻调用
stdin.listen(link.receive);                      // ssh 的 stdout 进来
```

## 线格式

```text
[u32 length][u8 kind][payload]                 length = 1 + payload.length
kind 0 hello   : [u32 received]
kind 1 message : [u32 seq][u32 received][u8 type][bytes]
kind 2 ack     : [u32 received]
type 1 request · 2 response · 3 error · 4 event · 5 binary
binary bytes   : [u32 streamId][u64 offset][raw]
```

只有一层成帧：续传所需的 `seq`/`received` 与消息类型同在 message 帧里。

## 三条必须遵守的规矩

1. **stdout 只放协议字节。** 人看的文字一律走 stderr。混进去的文字会被
   对端当成帧解析 —— 和登录 shell 的 `/etc/motd` 污染二进制流是同一个坑。
   `test/fixture_e2e_test.dart` 会检查这一点。
2. **未知方法回 `unsupported`，不断开连接。** 新旧版本因此能长期共存。
3. **版本取区间交集**，只有真的删了老客户端要用的接口才抬 `min`。

## 确认机制

每条 message 捎带本端已收到的条数（TCP 式捎带确认）。此外：

- 收到任何消息后，在本轮事件循环末尾补一个单独 `ack`，并在一次里合并。
  少了这条，**单向流量**（客户端只发事件、agent 只发指标）时对端没有
  消息可捎带，outbox 会一直涨到溢出。
- 收到 `hello` 后立刻回 `ack`：hello 本身不带进度，否则对端 outbox 不收敛。

## 重连

会话在远端活着（守护进程），连接断了再接回来时，两端都要记得自己走到
哪：

```dart
final channel = link.channel;
channel.restoreState(received: saved.received, sentSeq: saved.sentSeq);
link.establish();          // 互报进度 + 重放未确认的
```

`restoreState` 只能用在新建的通道上，否则抛 `ChannelException`。

## 测试

```sh
dart test                      # 全部，含两个真实进程的 e2e
dart test --exclude-tags e2e   # 跳过 e2e
```

`test/fixture_e2e_test.dart` 起两个真进程，用各自的 stdin/stdout 交叉
接线，验证握手、UTF-8/emoji 往返、事件、二进制流、outbox 收敛，以及
stdout 未被日志污染。
