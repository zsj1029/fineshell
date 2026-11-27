/// 协议包入口：行协议、可续传通道、JSON-RPC、文件与终端的消息形状。
///
/// 分层（自下而上）：
///
/// ```text
/// ChannelLink        一次传输（ssh 的 stdin/stdout、socket）
///   ↓
/// ResumableChannel   断线重连、不丢不重、心跳与静默检测
///   ↓
/// RpcPeer            请求 / 答复 / 通知
///   ↓
/// 方法表与消息形状     exec、pty、fs
/// ```
library;

export 'src/files.dart';
export 'src/handshake.dart';
export 'src/methods.dart';
export 'src/resumable_channel.dart';
export 'src/rpc_error.dart';
export 'src/rpc_peer.dart';
export 'src/streams.dart';
