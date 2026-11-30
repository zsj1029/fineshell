import 'dart:io';

import 'package:fineshell/commands/quick_command.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('fs-cmd-test-');
    path = '${dir.path}${Platform.pathSeparator}commands.json';
  });

  tearDown(() => dir.deleteSync(recursive: true));

  QuickCommandList open() =>
      QuickCommandList(store: QuickCommandStore(file: () => path));

  test('添加后重新打开仍在', () {
    final first = open();
    expect(first.add(name: '磁盘', command: 'df -h'), isTrue);

    final reopened = open();
    expect(reopened.commands.map((c) => c.name), ['磁盘']);
    expect(reopened.commands.single.command, 'df -h');
  });

  test('名称或命令为空白时不添加', () {
    final list = open();
    expect(list.add(name: '  ', command: 'ls'), isFalse);
    expect(list.add(name: 'ls', command: '   '), isFalse);
    expect(list.commands, isEmpty);
  });

  test('首尾空白被去掉', () {
    final list = open()..add(name: ' 负载 ', command: ' uptime ');
    expect(list.commands.single.name, '负载');
    expect(list.commands.single.command, 'uptime');
  });

  test('删除后重新打开也不在', () {
    final list = open()..add(name: 'a', command: 'echo a');
    final id = list.commands.single.id;
    list.remove(id);
    expect(open().commands, isEmpty);
  });

  test('解析失败时隔离备份，列表从空开始', () {
    File(path).writeAsStringSync('{ 不是 json');
    final list = open();
    expect(list.commands, isEmpty);
    expect(File('$path.broken').existsSync(), isTrue);
  });

  test('空文件不算损坏，不做隔离', () {
    File(path).writeAsStringSync('   ');
    expect(open().commands, isEmpty);
    expect(File('$path.broken').existsSync(), isFalse);
  });
}
