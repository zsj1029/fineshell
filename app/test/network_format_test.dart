import 'package:fineshell/network/network_panel.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('字节数的人读单位', () {
    expect(formatBytes(0), '0');
    expect(formatBytes(512), '512 B');
    expect(formatBytes(2048), '2.0 KB');
    expect(formatBytes(1306065), '1.2 MB');
    expect(formatBytes(19061107), '18.2 MB');
    expect(formatBytes(3 * 1024 * 1024 * 1024), '3.0 GB');
  });

  test('速率带 /s，并和累计字节区分开', () {
    expect(formatRate(0), '0');
    expect(formatRate(120), '120 B/s');
    expect(formatRate(2048), '2.0 KB/s');
    expect(formatRate(1306065), '1.2 MB/s');
    // 同一数字：累计不带 /s，速率带 /s。
    expect(formatBytes(2048), isNot(contains('/s')));
    expect(formatRate(2048), contains('/s'));
  });
}
