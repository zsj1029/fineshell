/// 主机配置的存取：格式、往返、损坏处理、分组。
library;

import 'dart:io';

import 'package:fineshell/hosts/host_profile.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  late HostStore store;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('fs_hosts_');
    store = HostStore(file: () => '${temp.path}/hosts.json');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  group('序列化', () {
    test('完整字段往返', () {
      final original = HostProfile.create(
        host: '192.168.17.59',
        name: '生产机',
        port: 2222,
        username: 'root',
        auth: AuthMethod.privateKey,
        group: '生产',
      ).copyWith(privateKeyPath: '~/.ssh/id_ed25519');

      final back = HostProfile.fromJson(original.toJson());
      expect(back.id, original.id);
      expect(back.name, '生产机');
      expect(back.host, '192.168.17.59');
      expect(back.port, 2222);
      expect(back.username, 'root');
      expect(back.auth, AuthMethod.privateKey);
      expect(back.privateKeyPath, '~/.ssh/id_ed25519');
      expect(back.group, '生产');
    });

    test('可选字段缺省时不写进 JSON', () {
      final profile = HostProfile.create(host: 'example.com');
      final json = profile.toJson();
      expect(json.containsKey('username'), isFalse);
      expect(json.containsKey('privateKeyPath'), isFalse);
      expect(json.containsKey('group'), isFalse);
      expect(json.containsKey('color'), isFalse);
      expect(json['port'], 22);
    });

    test('未知的认证方式退回跟随 ssh 配置', () {
      final profile = HostProfile.fromJson({
        'id': 'x',
        'host': 'h',
        'auth': 'some-future-method',
      });
      expect(profile.auth, AuthMethod.sshConfig);
    });

    test('lastSessionId 往返（只用于清理）', () {
      final profile = HostProfile.create(host: 'h')
          .copyWith(lastSessionId: 'abc123');
      expect(HostProfile.fromJson(profile.toJson()).lastSessionId, 'abc123');
      expect(
        HostProfile.create(host: 'h').toJson().containsKey('lastSessionId'),
        isFalse,
      );
    });

    test('destination 带用户名，端口另传', () {
      expect(
        HostProfile.create(host: 'h', username: 'root').destination,
        'root@h',
      );
      expect(HostProfile.create(host: 'h').destination, 'h');
      expect(
        HostProfile.create(host: 'h', username: 'root', port: 2222).destination,
        'root@h',
        reason: '端口不拼进 destination，由 -p 单独传',
      );
    });

    test('displayName 为空名时用主机地址', () {
      expect(HostProfile.create(host: 'a.b').displayName, 'a.b');
      expect(HostProfile.create(host: 'a.b', name: '名').displayName, '名');
    });

    test('id 唯一', () {
      final ids = {
        for (var i = 0; i < 500; i++) HostProfile.create(host: 'h').id,
      };
      expect(ids.length, 500);
    });
  });

  group('存储', () {
    test('保存后能读回', () {
      store.save([
        HostProfile.create(host: 'a', name: 'A'),
        HostProfile.create(host: 'b', name: 'B'),
      ]);
      final loaded = store.load();
      expect(loaded.map((h) => h.name), ['A', 'B']);
    });

    test('文件不存在返回空列表', () {
      expect(store.load(), isEmpty);
    });

    test('文件是可读的 JSON', () {
      store.save([HostProfile.create(host: 'a')]);
      final text = File('${temp.path}/hosts.json').readAsStringSync();
      expect(text, contains('"version": 1'));
      expect(text, contains('"hosts"'));
      // 带缩进，用户能直接看和改。
      expect(text, contains('\n  '));
    });

    test('损坏的文件被留成 .broken，不静默覆盖', () {
      final path = '${temp.path}/hosts.json';
      File(path).writeAsStringSync('{ 这不是 JSON');
      expect(store.load(), isEmpty);
      expect(File('$path.broken').existsSync(), isTrue);
      expect(File('$path.broken').readAsStringSync(), '{ 这不是 JSON');
    });

    test('保存是原子的：没有残留的 .tmp', () {
      store.save([HostProfile.create(host: 'a')]);
      expect(File('${temp.path}/hosts.json.tmp').existsSync(), isFalse);
      expect(File('${temp.path}/hosts.json').existsSync(), isTrue);
    });

    test('目录不存在时会创建', () {
      final nested = HostStore(file: () => '${temp.path}/a/b/hosts.json');
      nested.save([HostProfile.create(host: 'x')]);
      expect(File('${temp.path}/a/b/hosts.json').existsSync(), isTrue);
    });

    test('空文件当作没有主机', () {
      File('${temp.path}/hosts.json').writeAsStringSync('');
      expect(store.load(), isEmpty);
      // 空文件不该被当成损坏文件隔离。
      expect(File('${temp.path}/hosts.json.broken').existsSync(), isFalse);
    });

    test('中文与特殊字符合法往返', () {
      final name = '测试 "引号" \\ 反斜杠 \n 换行 😀';
      store.save([HostProfile.create(host: 'a', name: name)]);
      expect(store.load().single.name, name);
    });
  });

  group('列表', () {
    late HostList list;

    setUp(() => list = HostList(store: store));

    test('增删改都落盘', () {
      final profile = HostProfile.create(host: 'a', name: 'A');
      list.add(profile);
      expect(store.load().length, 1);

      list.update(profile.copyWith(name: 'A2'));
      expect(store.load().single.name, 'A2');

      list.remove(profile.id);
      expect(store.load(), isEmpty);
    });

    test('分组排序：未分组在前', () {
      list
        ..add(HostProfile.create(host: 'a', group: '生产'))
        ..add(HostProfile.create(host: 'b'))
        ..add(HostProfile.create(host: 'c', group: '测试'));

      final groups = list.byGroup.keys.toList();
      expect(groups.first, isNull);
      expect(groups.skip(1), ['生产', '测试'], reason: '按添加顺序，不是按码点');
    });

    test('分组名去重并排序', () {
      list
        ..add(HostProfile.create(host: 'a', group: 'B组'))
        ..add(HostProfile.create(host: 'b', group: 'A组'))
        ..add(HostProfile.create(host: 'c', group: 'B组'));
      expect(list.groups, ['B组', 'A组'], reason: '按首次出现顺序');
    });

    test('最近使用按时间倒序', () {
      final a = HostProfile.create(host: 'a');
      final b = HostProfile.create(host: 'b');
      list
        ..add(a)
        ..add(b)
        ..markConnected(a.id)
        ..markConnected(b.id);
      expect(list.recent.first.id, b.id);
    });

    test('notifyListeners 在变更时触发', () {
      var notified = 0;
      list.addListener(() => notified++);
      list.add(HostProfile.create(host: 'a'));
      expect(notified, 1);
      list.remove(list.hosts.first.id);
      expect(notified, 2);
    });

    test('byId 找不到返回 null', () {
      expect(list.byId('nope'), isNull);
    });

    test('copyWith 可以清除分组', () {
      final profile = HostProfile.create(host: 'a', group: 'g');
      expect(profile.copyWith(clearGroup: true).group, isNull);
      expect(profile.copyWith(group: 'g2').group, 'g2');
    });
  });
}
