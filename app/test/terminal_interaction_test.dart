/// 终端交互：滚动、选择、复制。
///
/// 这些都不需要窗口系统——xterm 内核的缓冲区可以直接查。
library;

import 'dart:async';

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:fineshell/terminal/terminal_controller.dart';
import 'package:fineshell/terminal/terminal_selection.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Terminal> _terminalWith(String data, {int rows = 5}) async {
  final terminal = Terminal();
  terminal.resize(40, rows);
  final done = Completer<void>();
  terminal.write(data, () => done.complete());
  await done.future;
  return terminal;
}

void main() {
  group('滚动', () {
    test('往上滚能翻到回滚区', () async {
      // 写 30 行，屏幕上只留 5 行。
      final lines = List.generate(30, (i) => 'line-$i').join('\r\n');
      final terminal = await _terminalWith(lines);
      final controller = TerminalController(terminal: terminal);

      expect(
        terminal.buffer.active.viewportY,
        terminal.buffer.active.baseY,
        reason: '新输出后应停在底部',
      );

      controller.scroll(-5);
      expect(
        terminal.buffer.active.viewportY,
        lessThan(terminal.buffer.active.baseY),
      );
      expect(controller.pinnedToBottom, isFalse);

      controller.scrollToBottom();
      expect(terminal.buffer.active.viewportY, terminal.buffer.active.baseY);
      expect(controller.pinnedToBottom, isTrue);
    });

    test('已经在底部时继续往下滚没有副作用', () async {
      final terminal = await _terminalWith('one line');
      final controller = TerminalController(terminal: terminal);
      final before = terminal.buffer.active.viewportY;
      controller.scroll(10);
      expect(terminal.buffer.active.viewportY, before);
    });

    test('粘在底部时有输出会跟随；翻上去后不跟随', () async {
      final lines = List.generate(30, (i) => 'line-$i').join('\r\n');
      final terminal = await _terminalWith(lines);
      final controller = TerminalController(terminal: terminal);

      // 粘在底部：新输出应把视口带到新底部。
      final done = Completer<void>();
      terminal.write('\r\nmore\r\n', () => done.complete());
      await done.future;
      controller.followOutput();
      expect(terminal.buffer.active.viewportY, terminal.buffer.active.baseY);

      // 翻上去之后，新输出不该把视口拽走。
      controller.scroll(-10);
      final watched = terminal.buffer.active.viewportY;
      final done2 = Completer<void>();
      terminal.write('\r\nyet more\r\n', () => done2.complete());
      await done2.future;
      controller.followOutput();
      expect(
        terminal.buffer.active.viewportY,
        watched,
        reason: '用户在看历史时不该被拽回底部',
      );
    });
  });

  group('选择', () {
    test('取单行的一段', () async {
      final terminal = await _terminalWith('hello world');
      final controller = TerminalController(terminal: terminal);
      final base = terminal.buffer.active.baseY;

      controller.select(
        TerminalSelection(
          startRow: base,
          startColumn: 0,
          endRow: base,
          endColumn: 5,
        ),
      );
      expect(controller.selectedText().trim(), 'hello');
    });

    test('跨行选择按行拼接', () async {
      final terminal = await _terminalWith('first\r\nsecond\r\nthird');
      final controller = TerminalController(terminal: terminal);
      final buffer = terminal.buffer.active;
      // 最后一行是光标所在，往上数。
      final last = buffer.baseY + buffer.cursorY;

      controller.select(
        TerminalSelection(
          startRow: last - 1,
          startColumn: 0,
          endRow: last,
          endColumn: 3,
        ),
      );
      final text = controller.selectedText();
      expect(text, contains('second'));
      expect(text, contains('thi'));
    });

    test('反向选择（从下往上拖）也能取到', () async {
      final terminal = await _terminalWith('alpha\r\nbeta');
      final controller = TerminalController(terminal: terminal);
      final buffer = terminal.buffer.active;
      final last = buffer.baseY + buffer.cursorY;

      // 起点在下、终点在上。
      controller.select(
        TerminalSelection(
          startRow: last,
          startColumn: 2,
          endRow: last - 1,
          endColumn: 3,
        ),
      );
      final text = controller.selectedText();
      // 归一化语义（与 xterm.js / VS Code 一致）：起点在 beta(2)，终点在
      // alpha(3)，归一化后 alpha 在前。所以首行取 alpha[3..]="ha"，
      // 末行取 beta[..2]="be"。列的归属跟着它所在的行，不随拖动方向翻转。
      final lines = text
          .split(String.fromCharCode(10))
          .map((l) => l.trimRight())
          .toList();
      expect(lines.first, 'ha');
      expect(lines.last, 'be');
    });

    test('清除选择后取到空串', () async {
      final terminal = await _terminalWith('text');
      final controller = TerminalController(terminal: terminal);
      controller.select(
        TerminalSelection(startRow: 0, startColumn: 0, endRow: 0, endColumn: 2),
      );
      controller.clearSelection();
      expect(controller.selectedText(), isEmpty);
    });

    test('滚动会清掉选择（否则选区会跟着漂）', () async {
      final lines = List.generate(30, (i) => 'line-$i').join('\r\n');
      final terminal = await _terminalWith(lines);
      final controller = TerminalController(terminal: terminal);
      controller.select(
        TerminalSelection(startRow: 0, startColumn: 0, endRow: 0, endColumn: 3),
      );
      controller.scroll(-3);
      expect(controller.selection, isNull);
    });

    test('全选包含回滚区和当前屏', () async {
      final lines = List.generate(30, (i) => 'line-$i').join('\r\n');
      final terminal = await _terminalWith(lines);
      final controller = TerminalController(terminal: terminal);

      controller.selectAll();
      final text = controller.selectedText();
      expect(text, contains('line-0'));
      expect(text, contains('line-29'));
      expect(controller.selection, isNotNull);
    });
  });
}
