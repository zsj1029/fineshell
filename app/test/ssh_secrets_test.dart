import 'package:fineshell/session/ssh_secrets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('密码与口令可以保存', () {
    expect(keepablePrompt("root@10.0.0.1's password: "), isTrue);
    expect(
      keepablePrompt('Enter passphrase for key /root/.ssh/id_ed25519:'),
      isTrue,
    );
    expect(keepablePrompt('请输入密码：'), isTrue);
    expect(keepablePrompt('请输入口令：'), isTrue);
  });

  test('一次性验证码不保存', () {
    expect(keepablePrompt('Verification code: '), isFalse);
    expect(keepablePrompt('Password: (one-time password)'), isFalse);
    expect(keepablePrompt('Enter OTP code: '), isFalse);
    expect(keepablePrompt('动态密码：'), isFalse);
    expect(keepablePrompt('验证码：'), isFalse);
  });

  test('与密码无关的提问不保存', () {
    expect(
      keepablePrompt('Are you sure you want to continue connecting?'),
      isFalse,
    );
  });
}
