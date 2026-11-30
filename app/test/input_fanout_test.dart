import 'package:fineshell/session/input_fanout.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('同步关闭：只发给来源终端', () {
    final sent = <String>[];
    fanOutInput<String>(
      source: 'a',
      all: const ['a', 'b', 'c'],
      sync: false,
      write: sent.add,
    );
    expect(sent, ['a']);
  });

  test('同步开启：发给所有终端，顺序与列表一致', () {
    final sent = <String>[];
    fanOutInput<String>(
      source: 'b',
      all: const ['a', 'b', 'c'],
      sync: true,
      write: sent.add,
    );
    expect(sent, ['a', 'b', 'c']);
  });

  test('同步开启但只有来源一个终端：只发一次', () {
    final sent = <String>[];
    fanOutInput<String>(
      source: 'a',
      all: const ['a'],
      sync: true,
      write: sent.add,
    );
    expect(sent, ['a']);
  });
}
