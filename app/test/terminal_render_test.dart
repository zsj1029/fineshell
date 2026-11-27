/// 渲染层的测试：用 xterm 内核解析字节，再检查把缓冲区解成的样式段。
///
/// 这些测试不需要窗口系统（`flutter_tester` 就能跑），所以在没装 C++
/// 工具链的机器上也能验证最要紧的事：颜色、粗体、宽字符、清屏、光标。
library;

import 'dart:async';

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:finalshell/terminal/terminal_screen.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

/// 把一段 ANSI 字节喂进内核，等它解析完。
Future<Terminal> _terminalWith(String data) async {
  final terminal = Terminal();
  final done = Completer<void>();
  terminal.write(data, () => done.complete());
  await done.future;
  return terminal;
}

void main() {
  group('配色', () {
    test('256 色表：16 基础 + 216 立方 + 24 灰阶', () {
      final palette = buildPalette(
        List<Color>.generate(16, (i) => Colors.black),
      );
      expect(palette.length, 256);
      // 立方体起点在索引 16，值应为 (0,0,0)。
      expect(palette[16], const Color.fromARGB(255, 0, 0, 0));
      // 立方体的最后一格 (5,5,5) → 255。
      expect(palette[231], const Color.fromARGB(255, 255, 255, 255));
      // 灰阶起点 232，最少 8。
      expect(palette[232], const Color.fromARGB(255, 8, 8, 8));
    });
  });

  group('把一行解成样式段', () {
    test('纯文本是一段，用默认前景色', () async {
      final terminal = await _terminalWith('hello');
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final line = buffer.getLine(buffer.baseY)!;
      final runs = painter.runs(line, buffer.getNullCell());

      final text = runs.map((r) => r.text).join();
      expect(text.trimRight(), 'hello');
      expect(runs.first.style.color, TerminalPalette.dark.foreground);
    });

    test('SGR 换色会产生新的段', () async {
      // \x1b[31m 红色，\x1b[32m 绿色，\x1b[0m 复位。
      final terminal = await _terminalWith('\x1b[31mred\x1b[32mgreen\x1b[0mplain');
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final line = buffer.getLine(buffer.baseY)!;
      final runs = painter.runs(line, buffer.getNullCell());

      final red = runs.firstWhere((r) => r.text.startsWith('red'));
      final green = runs.firstWhere((r) => r.text.startsWith('green'));
      final plain = runs.firstWhere((r) => r.text.startsWith('plain'));

      expect(red.style.color, TerminalPalette.dark.palette[1]);
      expect(green.style.color, TerminalPalette.dark.palette[2]);
      expect(plain.style.color, TerminalPalette.dark.foreground);
    });

    test('粗体保留在样式里', () async {
      final terminal = await _terminalWith('\x1b[1mbold\x1b[0m');
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final runs =
          painter.runs(buffer.getLine(buffer.baseY)!, buffer.getNullCell());
      expect(
        runs.firstWhere((r) => r.text.startsWith('bold')).style.fontWeight,
        FontWeight.w700,
      );
    });

    test('背景色单独成段', () async {
      final terminal = await _terminalWith('\x1b[41mBG\x1b[0m');
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final runs =
          painter.runs(buffer.getLine(buffer.baseY)!, buffer.getNullCell());
      final bg = runs.firstWhere((r) => r.text.startsWith('BG'));
      expect(bg.style.backgroundColor, TerminalPalette.dark.palette[1]);
    });

    test('反显把前景背景对调', () async {
      final terminal = await _terminalWith('\x1b[7mINV\x1b[0m');
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final runs =
          painter.runs(buffer.getLine(buffer.baseY)!, buffer.getNullCell());
      final inv = runs.firstWhere((r) => r.text.startsWith('INV'));
      expect(inv.style.color, TerminalPalette.dark.background);
    });

    test('宽字符（CJK）占两格，后半格补空格', () async {
      final terminal = await _terminalWith('中文');
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final line = buffer.getLine(buffer.baseY)!;
      final runs = painter.runs(line, buffer.getNullCell());
      final text = runs.map((r) => r.text).join();
      // 每个汉字占两格：字符 + 一个补位空格，所以是 "中 文 "。
      // 它决定了一行里后续字符的横向位置。
      expect(text.trimRight(), '中 文');
      expect(text.startsWith('中 文'), isTrue);
    });
  });

  group('缓冲区', () {
    test('清屏后只剩新内容', () async {
      final terminal = await _terminalWith('old\x1b[2J\x1b[Hnew');
      final buffer = terminal.buffer.active;
      expect(buffer.getLine(0)!.translateToString(true), 'new');
    });

    test('光标位置随输出移动', () async {
      final terminal = await _terminalWith('abc');
      final buffer = terminal.buffer.active;
      expect(buffer.cursorX, 3);
      expect(buffer.cursorY, 0);
    });

    test('换行后光标下移', () async {
      final terminal = await _terminalWith('line1\r\nline2');
      final buffer = terminal.buffer.active;
      expect(buffer.cursorY, 1);
      expect(buffer.getLine(0)!.translateToString(true), 'line1');
      expect(buffer.getLine(1)!.translateToString(true), 'line2');
    });

    test('UTF-8 中文与 emoji 正确落到缓冲区', () async {
      final terminal = await _terminalWith('中文 😀 ok');
      final buffer = terminal.buffer.active;
      final text = buffer.getLine(0)!.translateToString(true);
      expect(text, contains('中文'));
      expect(text, contains('😀'));
      expect(text, contains('ok'));
    });

    test('256 色与真彩色', () async {
      // 196 = 立方体里的纯红；真彩色用 38;2;r;g;b。
      final terminal = await _terminalWith(
        '\x1b[38;5;196mP\x1b[38;2;1;2;3mT\x1b[0m',
      );
      final painter = TerminalLinePainter(
        palette: TerminalPalette.dark,
        );
      final buffer = terminal.buffer.active;
      final runs =
          painter.runs(buffer.getLine(buffer.baseY)!, buffer.getNullCell());
      final p = runs.firstWhere((r) => r.text.startsWith('P'));
      final t = runs.firstWhere((r) => r.text.startsWith('T'));
      expect(p.style.color, const Color.fromARGB(255, 255, 0, 0));
      expect(t.style.color, const Color.fromARGB(255, 1, 2, 3));
    });
  });

  group('终端大小', () {
    test('resize 改变缓冲区的列数', () async {
      final terminal = await _terminalWith('x');
      terminal.resize(100, 40);
      final buffer = terminal.buffer.active;
      expect(buffer.getLine(0)!.length, 100);
    });
  });
}
