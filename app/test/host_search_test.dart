import 'package:fineshell/hosts/host_list_panel.dart';
import 'package:fineshell/hosts/host_profile.dart';
import 'package:flutter_test/flutter_test.dart';

HostProfile _host(String id, String name, String host, {String? user}) =>
    HostProfile(
      id: id,
      name: name,
      host: host,
      username: user,
      auth: AuthMethod.sshConfig,
    );

void main() {
  final web = _host('1', 'web-1', '10.0.0.1', user: 'deploy');
  final db = _host('2', '数据库', '10.0.0.2');
  final cache = _host('3', 'cache', '192.168.1.9');
  final groups = <String?, List<HostProfile>>{
    null: [web],
    '生产': [db, cache],
  };

  test('空关键字原样返回', () {
    expect(filterHostGroups(groups, '  '), same(groups));
  });

  test('按名称过滤，不区分大小写', () {
    final result = filterHostGroups(groups, 'WEB');
    expect(result.keys, [null]);
    expect(result[null], [web]);
  });

  test('按地址过滤', () {
    final result = filterHostGroups(groups, '192.168');
    expect(result, {
      '生产': [cache],
    });
  });

  test('按用户名过滤', () {
    final result = filterHostGroups(groups, 'deploy');
    expect(result, {
      null: [web],
    });
  });

  test('组名命中时整组保留', () {
    final result = filterHostGroups(groups, '生产');
    expect(result['生产'], [db, cache]);
  });

  test('没有命中的组被去掉', () {
    expect(filterHostGroups(groups, 'nothing-matches'), isEmpty);
  });
}
