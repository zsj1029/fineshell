// 预览卡片必须按内容收缩：之前它被 OverlayPortal 的紧约束拉成了整屏大小，
// 表现为「和软件一样宽的大黑框，内容很少」。
//
// 注意：终端写入的回调在 widget 测试的 fake async 里不会触发，必须放在
// `tester.runAsync` 里等，否则测试会挂住（踩过：整套测试跑不完）。
import 'dart:async';

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:fineshell/terminal/terminal_minimap.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Terminal> _terminal(WidgetTester tester) async {
  final terminal = Terminal();
  terminal.resize(80, 10);
  await tester.runAsync(() async {
    final done = Completer<void>();
    terminal.write(
      List.generate(40, (i) => 'line $i 的内容').join('\r\n\r\n'),
      () => done.complete(),
    );
    await done.future;
  });
  return terminal;
}

void main() {
  testWidgets('预览卡片按内容大小，不会撑满整屏', (tester) async {
    final terminal = await _terminal(tester);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        // Stack 模拟浮层：子节点拿松约束。
        child: Stack(children: [TerminalPeek(terminal: terminal, line: 10)]),
      ),
    );
    final size = tester.getSize(find.byType(TerminalPeek));
    // 一行 11.5 × 1.4 ≈ 16px，预览最多 21 行 ≈ 340px。
    expect(size.height, lessThan(400));
    expect(size.width, lessThanOrEqualTo(460));
  });

  testWidgets('没有 hover 行时什么都不画', (tester) async {
    final terminal = await _terminal(tester);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Stack(children: [TerminalPeek(terminal: terminal, line: null)]),
      ),
    );
    expect(tester.getSize(find.byType(TerminalPeek)), Size.zero);
  });
}
