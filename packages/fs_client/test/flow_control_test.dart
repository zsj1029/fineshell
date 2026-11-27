/// 终端流控：输出远快于消费时，不能把内存撑爆。
///
/// 这是「看起来能用但半夜 OOM」的那类问题：`cat` 一个大文件，agent 把
/// PTY 读到的所有数据都塞进协议队列，队列无限增长。流控的作用不是让
/// 它变快，而是**把压力挡在源头**——不读，进程就阻塞在写上。
///
/// 测试用两个跨平台的小程序代替 `seq`（Windows 上不一定有）：
/// 用 shell 自带的循环打印编号，不依赖任何外部命令。
@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'harness.dart';

/// 回车。终端的「执行」是 CR 而不是 CRLF。
final _enter = String.fromCharCode(13);

/// 打印 [count] 行编号的命令。
///
/// 用 raw string 写脚本体：`$` 在普通字符串里是插值起点，而 shell 变量
/// 大量用到 `$`，两者混在一起几乎必然写错。行数用占位符事后替换。
String numberedLines(int count) {
  final cr = _enter;
  if (Platform.isWindows) {
    // PowerShell 的 `1..N` 直接逐行打印，不依赖块语法。
    // 试过 `for (...) { ... }; ...` 和 `1..N | ForEach-Object { ... }`：
    // 带花括号的写法会让 PowerShell 认为语句未结束，命令停在续行提示符
    // 上不执行（实测确认）。`1..N` 没有这个问题。
    return '1..$count$cr';
  }
  const script =
      r'i=1; while [ $i -le COUNT ]; do echo R$i; i=$((i+1)); done; echo DONE-COUNT';
  return script.replaceAll('COUNT', '$count') + cr;
}

/// 打印 [lines] 行、每行 100 字节的命令。
String bigOutput(int lines) {
  final cr = _enter;
  if (Platform.isWindows) {
    // 每行 100 个字符。用 `%` 别名而非 `ForEach-Object`，仍然需要块语法，
    // 所以换成字符串拼接：每个数字重复 100 次。
    return '1..$lines | % { "X" * 100 }$cr';
  }
  // printf 的宽度用 %0100d，避免依赖 seq / yes。
  const script =
      r'i=1; while [ $i -le LINES ]; do printf "%0100d\n" $i; i=$((i+1)); done';
  return script.replaceAll('LINES', '$lines') + cr;
}

void main() {
  test('客户端慢速消费时，输出仍然持续前进（ack 生效）', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final terminal = await pair.client.openTerminal(columns: 100, rows: 30);

    var received = 0;
    final subscription = terminal.output.listen(
      (chunk) => received += chunk.length,
      onError: (Object _) {},
    );

    // 约 2 MB 输出，远超 128 KiB 的高水位。
    await terminal.write(bigOutput(20000));
    await Future<void>.delayed(const Duration(seconds: 5));

    final first = received;
    await Future<void>.delayed(const Duration(seconds: 4));
    final second = received;

    expect(
      second,
      greaterThan(first),
      reason: '确认机制没生效：服务端停在水位上一动不动（已收 $second 字节）',
    );
    expect(
      second,
      greaterThan(200 * 1024),
      reason: '只收到 $second 字节，输出被卡住了',
    );

    await subscription.cancel();
    await terminal.kill(9);
    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('大量输出一条不丢', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final terminal = await pair.client.openTerminal(columns: 100, rows: 30);
    final output = StringBuffer();
    terminal.output
        .map((b) => utf8.decode(b, allowMalformed: true))
        .listen(output.write, onError: (Object _) {});

    // PowerShell 的逐行输出比 sh 慢，行数按平台调。
    final count = Platform.isWindows ? 300 : 2000;
    await terminal.write(numberedLines(count));

    // 结束判据按平台不同：Windows 的 `1..N` 没有收尾标记，就等最后一个
    // 编号出现；sh 分支有 DONE-N。
    final needle = Platform.isWindows ? '\n$count' : 'DONE-$count';
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!output.toString().contains(needle)) {
      if (DateTime.now().isAfter(deadline)) {
        fail('没等到结束标记；已收 ${output.length} 字符');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    // 抽查中间几行确实都在（不是只有头尾）。
    final text = output.toString();
    for (final number in [1, count ~/ 4, count ~/ 2, count - 1, count]) {
      expect(
        RegExp('(^|[^0-9])$number(\\D|\$)').hasMatch(text),
        isTrue,
        reason: '第 $number 行丢了',
      );
    }

    await terminal.kill(9);
    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 3)));
}
