/// 登录方式。
///
/// 单独放在这里（不依赖 Flutter）：`host_session.dart` 和纯 Dart 的
/// smoke 工具都要用它，不能为了一个枚举把 Flutter foundation 拉进来。
library;

enum AuthMethod {
  /// 交给系统 ssh 自己的配置（`~/.ssh/config`、ssh-agent、默认密钥）。
  /// 最省事，也是应用不接触凭据的一种。
  sshConfig,

  /// 连接时用 askpass 弹窗问密码；不落盘。
  password,

  /// 使用指定的私钥文件；有口令时同样弹窗。
  privateKey,
}
