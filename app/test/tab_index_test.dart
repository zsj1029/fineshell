import 'package:fineshell/main.dart' show activeTabAfterClose;
import 'package:flutter_test/flutter_test.dart';

/// 关标签后的活动索引：越界会直接抛 `Invalid argument(s): 0`
/// （`clamp(0, -1)`），这是实测踩过的。
void main() {
  test('关掉最后一个标签时回到 0', () {
    expect(activeTabAfterClose(active: 0, closed: 0, remaining: 0), 0);
    expect(activeTabAfterClose(active: 3, closed: 3, remaining: 0), 0);
  });

  test('关掉当前标签之前的，活动索引前移', () {
    expect(activeTabAfterClose(active: 2, closed: 0, remaining: 2), 1);
    expect(activeTabAfterClose(active: 3, closed: 1, remaining: 3), 2);
  });

  test('关掉当前标签，落到原来的下一个', () {
    expect(activeTabAfterClose(active: 1, closed: 1, remaining: 2), 1);
    expect(activeTabAfterClose(active: 0, closed: 0, remaining: 2), 0);
  });

  test('关掉最后一个但前面还有：clamp 到新的最后一个', () {
    expect(activeTabAfterClose(active: 2, closed: 2, remaining: 2), 1);
  });

  test('关掉当前标签之后的，活动索引不变', () {
    expect(activeTabAfterClose(active: 0, closed: 2, remaining: 2), 0);
  });
}
