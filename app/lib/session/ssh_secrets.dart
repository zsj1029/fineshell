/// 判断 ssh 的提示是不是「可以保存的密码」：密码、私钥口令；一次性验证码不算。
///
/// 移植自 BaoCode `lib/remote/ssh_passwords.dart` 的 `keepable`（见 VENDOR.md）。
/// 抽成纯函数，便于测试。
library;

final _notKeepable = RegExp(
  r'one-time|otp|verification|token|code|dynamic|passcode|mfa|2fa|totp|authenticator|动态|验证码|验证',
  caseSensitive: false,
);

/// 提示里问的是密码或口令，且不是一次性验证码。
bool keepablePrompt(String text) {
  final lower = text.toLowerCase();
  final asksSecret =
      lower.contains('password') ||
      lower.contains('passphrase') ||
      text.contains('密码') ||
      text.contains('口令');
  return asksSecret && !_notKeepable.hasMatch(text);
}
