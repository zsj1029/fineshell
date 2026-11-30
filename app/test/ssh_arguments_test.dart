/// 连接参数：这些值不对就连不上，而且很难从现象反推，所以逐个断言。
library;

import 'package:fineshell/hosts/host_profile.dart' show AuthMethod;
import 'package:fineshell/session/host_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ssh 参数', () {
    test('默认：不要终端、关转义、保活、自动记指纹', () {
      final args = HostSession.sshArguments(destination: 'root@10.0.0.2');
      expect(args, containsAll(['-T', '-e', 'none']));
      expect(args, containsAll(['-o', 'ServerAliveInterval=15']));
      expect(args, containsAll(['-o', 'ServerAliveCountMax=3']));
      expect(args, containsAll(['-o', 'StrictHostKeyChecking=accept-new']));
      expect(args.last, 'root@10.0.0.2');
    });

    test('-e none 是成对出现的（漏一个就会解析错）', () {
      final args = HostSession.sshArguments(destination: 'h');
      final index = args.indexOf('-e');
      expect(index, greaterThanOrEqualTo(0));
      expect(args[index + 1], 'none');
      expect(args[index + 1], isNot(startsWith('-')));
    });

    test('端口 22 不写 -p', () {
      final args = HostSession.sshArguments(destination: 'h', port: 22);
      expect(args, isNot(contains('-p')));
    });

    test('非 22 端口写 -p 与端口号', () {
      final args = HostSession.sshArguments(destination: 'h', port: 2222);
      final index = args.indexOf('-p');
      expect(index, greaterThanOrEqualTo(0));
      expect(args[index + 1], '2222');
    });

    test('私钥写成 -i', () {
      final args = HostSession.sshArguments(
        destination: 'h',
        privateKeyPath: '/home/me/.ssh/id_ed25519',
      );
      final index = args.indexOf('-i');
      expect(index, greaterThanOrEqualTo(0));
      expect(args[index + 1], '/home/me/.ssh/id_ed25519');
    });

    test('空私钥路径不写 -i', () {
      final args = HostSession.sshArguments(
        destination: 'h',
        privateKeyPath: '',
      );
      expect(args, isNot(contains('-i')));
    });

    test('目标地址永远在最后（ssh 要求位置参数在选项之后）', () {
      final args = HostSession.sshArguments(
        destination: 'me@host',
        port: 2200,
        privateKeyPath: '/k',
      );
      expect(args.last, 'me@host');
      expect(args.where((a) => a == 'me@host').length, 1);
    });

    test('每个 -o 后面都跟着一个 key=value', () {
      final args = HostSession.sshArguments(destination: 'h', port: 2200);
      final options = <String>[];
      for (var i = 0; i < args.length - 1; i++) {
        if (args[i] == '-o') options.add(args[i + 1]);
      }
      expect(options, isNotEmpty);
      for (final option in options) {
        expect(option, contains('='), reason: '"$option" 不像 key=value');
      }
    });

    test('密码模式只走密码 / keyboard-interactive，禁用公钥', () {
      final args = HostSession.sshArguments(
        destination: 'h',
        auth: AuthMethod.password,
        privateKeyPath: '/should/not/be/used',
      );
      expect(
        args,
        containsAll(['PreferredAuthentications=password,keyboard-interactive']),
      );
      expect(args, containsAll(['PubkeyAuthentication=no']));
      expect(args, isNot(contains('-i')));
    });

    test('私钥模式只走公钥，并限定指定文件', () {
      final args = HostSession.sshArguments(
        destination: 'h',
        auth: AuthMethod.privateKey,
        privateKeyPath: '/k',
      );
      expect(args, containsAll(['PreferredAuthentications=publickey']));
      expect(args, containsAll(['IdentitiesOnly=yes']));
      expect(args, containsAll(['-i', '/k']));
      expect(args, isNot(contains('PubkeyAuthentication=no')));
    });

    test('跟随 ssh 配置时不额外限制认证方式', () {
      final args = HostSession.sshArguments(
        destination: 'h',
        auth: AuthMethod.sshConfig,
      );
      expect(args, isNot(contains('PubkeyAuthentication=no')));
      expect(args, isNot(contains('IdentitiesOnly=yes')));
      expect(
        args.where((a) => a.startsWith('PreferredAuthentications=')),
        isEmpty,
      );
    });
  });
}
