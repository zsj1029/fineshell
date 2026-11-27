/// 按键映射：用 xterm 的编码器逐键验证。
///
/// 关键点：Ctrl+C 必须发出 0x03。之前手写的映射表读 `event.character`，
/// 而 Ctrl+C 的 character 是 null，整个 Ctrl 分支不执行——这是
/// 「Ctrl+C 没反应」的根因。
///
/// 现在走 `bao_xterm` 的 `evaluateKeyboardEvent`（xterm.js 的移植），
/// 它按 `keyCode` 分派，不依赖 character。
library;

import 'package:finalshell/terminal/terminal_keys.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 逻辑键 → 物理键（测试里只需要几个常用的）。
PhysicalKeyboardKey _physicalOf(LogicalKeyboardKey key) => switch (key) {
  LogicalKeyboardKey.keyA => PhysicalKeyboardKey.keyA,
  LogicalKeyboardKey.keyC => PhysicalKeyboardKey.keyC,
  LogicalKeyboardKey.keyD => PhysicalKeyboardKey.keyD,
  LogicalKeyboardKey.keyL => PhysicalKeyboardKey.keyL,
  LogicalKeyboardKey.keyZ => PhysicalKeyboardKey.keyZ,
  LogicalKeyboardKey.enter => PhysicalKeyboardKey.enter,
  LogicalKeyboardKey.escape => PhysicalKeyboardKey.escape,
  LogicalKeyboardKey.tab => PhysicalKeyboardKey.tab,
  LogicalKeyboardKey.backspace => PhysicalKeyboardKey.backspace,
  LogicalKeyboardKey.arrowUp => PhysicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown => PhysicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowLeft => PhysicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight => PhysicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.home => PhysicalKeyboardKey.home,
  LogicalKeyboardKey.end => PhysicalKeyboardKey.end,
  LogicalKeyboardKey.delete => PhysicalKeyboardKey.delete,
  LogicalKeyboardKey.pageUp => PhysicalKeyboardKey.pageUp,
  LogicalKeyboardKey.pageDown => PhysicalKeyboardKey.pageDown,
  LogicalKeyboardKey.f1 => PhysicalKeyboardKey.f1,
  LogicalKeyboardKey.f5 => PhysicalKeyboardKey.f5,
  LogicalKeyboardKey.digit1 => PhysicalKeyboardKey.digit1,
  LogicalKeyboardKey.minus => PhysicalKeyboardKey.minus,
  LogicalKeyboardKey.space => PhysicalKeyboardKey.space,
  _ => PhysicalKeyboardKey.keyA,
};

KeyEvent _key(
  LogicalKeyboardKey logical, {
  String? character,
}) => KeyDownEvent(
  physicalKey: _physicalOf(logical),
  logicalKey: logical,
  character: character,
  timeStamp: Duration.zero,
);

/// 按住修饰键跑一段，结束后松开。
///
/// `simulateKeyDownEvent` 会同时更新 `HardwareKeyboard` 的状态，
/// 所以 translateKey 能读到修饰键。
Future<void> _holding(
  LogicalKeyboardKey modifier,
  Future<void> Function() body,
) async {
  await simulateKeyDownEvent(modifier);
  try {
    await body();
  } finally {
    await simulateKeyUpEvent(modifier);
  }
}

void main() {
  // 需要 ServicesBinding 才能读 HardwareKeyboard.instance。
  TestWidgetsFlutterBinding.ensureInitialized();

  group('控制键', () {
    test('Enter / Tab / Escape / Backspace', () {
      expect(translateKey(_key(LogicalKeyboardKey.enter)), '\r');
      expect(translateKey(_key(LogicalKeyboardKey.tab)), '\t');
      expect(translateKey(_key(LogicalKeyboardKey.escape)), '\x1b');
      expect(translateKey(_key(LogicalKeyboardKey.backspace)), '\x7f');
    });

    test('Delete / PageUp / PageDown', () {
      expect(translateKey(_key(LogicalKeyboardKey.delete)), '\x1b[3~');
      expect(translateKey(_key(LogicalKeyboardKey.pageUp)), '\x1b[5~');
      expect(translateKey(_key(LogicalKeyboardKey.pageDown)), '\x1b[6~');
    });
  });

  group('方向键的两种编码', () {
    test('普通模式是 CSI', () {
      expect(translateKey(_key(LogicalKeyboardKey.arrowUp)), '\x1b[A');
      expect(translateKey(_key(LogicalKeyboardKey.arrowDown)), '\x1b[B');
      expect(translateKey(_key(LogicalKeyboardKey.arrowRight)), '\x1b[C');
      expect(translateKey(_key(LogicalKeyboardKey.arrowLeft)), '\x1b[D');
    });

    test('application cursor keys 模式是 SS3', () {
      // vim / less 会切到这个模式；用错了方向键会变成乱码。
      expect(
        translateKey(
          _key(LogicalKeyboardKey.arrowUp),
          applicationCursorKeys: true,
        ),
        '\x1bOA',
      );
      expect(
        translateKey(
          _key(LogicalKeyboardKey.arrowLeft),
          applicationCursorKeys: true,
        ),
        '\x1bOD',
      );
    });

    test('Home / End', () {
      expect(translateKey(_key(LogicalKeyboardKey.home)), '\x1b[H');
      expect(translateKey(_key(LogicalKeyboardKey.end)), '\x1b[F');
    });
  });

  group('功能键', () {
    test('F1 / F5', () {
      expect(translateKey(_key(LogicalKeyboardKey.f1)), '\x1bOP');
      expect(translateKey(_key(LogicalKeyboardKey.f5)), '\x1b[15~');
    });
  });

  group('Ctrl 组合（之前完全失效的部分）', () {
    test('Ctrl+C 发出 0x03（中断）', () async {
      await _holding(LogicalKeyboardKey.controlLeft, () async {
        expect(
          translateKey(_key(LogicalKeyboardKey.keyC)),
          '\x03',
          reason: 'Ctrl+C 必须是 0x03，否则 shell 收不到中断',
        );
      });
    });

    test('Ctrl+A..Ctrl+Z 是 0x01..0x1A', () async {
      await _holding(LogicalKeyboardKey.controlLeft, () async {
        for (final (key, expected) in [
          (LogicalKeyboardKey.keyA, 0x01),
          (LogicalKeyboardKey.keyC, 0x03),
          (LogicalKeyboardKey.keyD, 0x04),
          (LogicalKeyboardKey.keyL, 0x0C),
          (LogicalKeyboardKey.keyZ, 0x1A),
        ]) {
          expect(
            translateKey(_key(key)),
            String.fromCharCode(expected),
            reason: 'Ctrl+${key.keyLabel}',
          );
        }
      });
    });

    test('Ctrl+方向键带修饰符参数', () async {
      await _holding(LogicalKeyboardKey.controlLeft, () async {
        // shell 里 Ctrl+Left 跳一个词，编码带 `;5`。
        final left = translateKey(_key(LogicalKeyboardKey.arrowLeft));
        expect(left, isNotNull);
        expect(
          left,
          contains(';5'),
          reason: 'Ctrl+Left 应该带修饰符参数，实际是 $left',
        );
      });
    });
  });

  group('普通字符', () {
    test('ASCII 可打印字符原样发出', () {
      expect(
        translateKey(_key(LogicalKeyboardKey.keyA, character: 'a')),
        'a',
      );
      expect(
        translateKey(_key(LogicalKeyboardKey.digit1, character: '1')),
        '1',
      );
      expect(
        translateKey(_key(LogicalKeyboardKey.space, character: ' ')),
        ' ',
      );
    });

    test('isPlainCharacter 只认 ASCII', () {
      expect(
        isPlainCharacter(_key(LogicalKeyboardKey.keyA, character: 'a')),
        isTrue,
      );
      expect(
        isPlainCharacter(_key(LogicalKeyboardKey.keyA, character: '中')),
        isFalse,
        reason: '中文交给输入法',
      );
      expect(isPlainCharacter(_key(LogicalKeyboardKey.enter)), isFalse);
    });
  });
}
