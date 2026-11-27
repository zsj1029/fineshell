/// 按键 → 终端要的字节。
///
/// ## 为什么用 xterm 的编码器而不是手写映射表
///
/// 我第一版手写了一张 if-else 表，**Ctrl 组合完全不工作**：代码读
/// `event.character`，而 Ctrl+C 的 character 是 null（引擎不给字符），
/// 整个分支不执行。
///
/// `bao_xterm` 里已经有一份完整实现——`evaluateKeyboardEvent`，它是
/// xterm.js `common/input/Keyboard.ts` 的逐行移植，覆盖了所有控制键、
/// 两种光标键编码、Ctrl/Alt/Meta 组合、数字键盘、F1–F24。直接用它，
/// 而不是自己再发明一遍。
///
/// 中间这层 `TerminalKeyboardEvent` 的职责是把 Flutter 的 `KeyEvent`
/// 转成 DOM `KeyboardEvent` 的语义（`keyCode` / `key` / `code`）——
/// xterm 的编码器按 `keyCode` 分派，这是老式 DOM 的做法。
///
/// DOM 转换这套做法参照了 BaoCode 的 `terminal_keyboard.dart`（同一套
/// 思路：用 Flutter SDK 自带的 `kWebToPhysicalKey` / `kWebToLogicalKey`
/// 反查 DOM 的名字），但代码是本仓库自行编写的。
library;

import 'package:bao_xterm/common/input/keyboard.dart';
import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:bao_xterm/common/types.dart';
import 'package:flutter/services.dart';

/// 一行按键在 DOM 语义下的样子。
///
/// 只保留 xterm 的编码器读的那几个字段。
class TerminalKeyEvent {
  const TerminalKeyEvent({
    required this.altKey,
    required this.ctrlKey,
    required this.shiftKey,
    required this.metaKey,
    required this.keyCode,
    required this.key,
    required this.code,
    this.type = 'keydown',
    this.character,
  });

  /// 从 Flutter 的按键事件构造。
  factory TerminalKeyEvent.from(KeyEvent event) {
    final pressed = HardwareKeyboard.instance.logicalKeysPressed;
    final shift =
        pressed.contains(LogicalKeyboardKey.shiftLeft) ||
        pressed.contains(LogicalKeyboardKey.shiftRight);
    final code = domCodeOf(event.physicalKey);
    final key = domKeyOf(event, shiftKey: shift);
    return TerminalKeyEvent(
      altKey:
          pressed.contains(LogicalKeyboardKey.altLeft) ||
          pressed.contains(LogicalKeyboardKey.altRight),
      ctrlKey:
          pressed.contains(LogicalKeyboardKey.controlLeft) ||
          pressed.contains(LogicalKeyboardKey.controlRight),
      shiftKey: shift,
      metaKey:
          pressed.contains(LogicalKeyboardKey.metaLeft) ||
          pressed.contains(LogicalKeyboardKey.metaRight),
      // `keyCode` 按 DOM 的形状算：功能键按名字查表，字母按 key 推，
      // 其余按 US 布局的物理位置查。
      keyCode: domKeyCodeOf(
        code: code,
        key: key,
        logicalKey: event.logicalKey,
      ),
      key: key,
      code: code,
      type: event is KeyUpEvent ? 'keyup' : 'keydown',
      character: _printable(event.character),
    );
  }

  final bool altKey;
  final bool ctrlKey;
  final bool shiftKey;
  final bool metaKey;

  /// DOM 的 legacy `keyCode`。
  final int keyCode;

  /// DOM 的 `key`（字符，或 `Enter` / `ArrowUp` 这类名字）。
  final String key;

  /// DOM 的 `code`（US 键盘上的物理位置）。
  final String code;

  final String type;

  /// 这个键打出来的字符（可打印时）。
  final String? character;

  /// 转成 xterm 编码器要的形状。
  IKeyboardEvent toXterm() => IKeyboardEvent(
    altKey: altKey,
    ctrlKey: ctrlKey,
    shiftKey: shiftKey,
    metaKey: metaKey,
    keyCode: keyCode,
    key: key,
    type: type,
    code: code,
  );
}

/// 把一个按键翻成要发给进程的字节；不该终端处理时返回 null。
///
/// [applicationCursorKeys] 来自内核的 `applicationCursorKeysMode`——
/// vim / less 会切到它，方向键的编码从 `ESC [ A` 变成 `ESC O A`。
String? translateKey(
  KeyEvent event, {
  bool applicationCursorKeys = false,
}) {
  final terminalEvent = TerminalKeyEvent.from(event);

  // **普通字符先处理**：xterm 的编码器只管控制键，它对「打印字符」的
  // 分支要求 `keyCode >= 48`，空格（32）都进不去。这不是 bug——xterm.js
  // 在浏览器里靠 `keypress` 的 `charCode` 处理字符，而 Flutter 没有这个
  // 事件，只能我们自己从 `character` 取。
  //
  // 只认 ASCII：非 ASCII（中文、emoji）让输入法走，否则会打两遍。
  final plain = event.character;
  if (plain != null && plain.isNotEmpty) {
    final code = plain.codeUnitAt(0);
    if (code >= 0x20 && code < 0x7F) {
      // 带了 Ctrl / Alt / Meta 的组合不是普通字符，交给编码器。
      final modifiers = terminalEvent;
      if (!modifiers.ctrlKey && !modifiers.altKey && !modifiers.metaKey) {
        return plain;
      }
    }
  }

  final result = evaluateKeyboardEvent(
    terminalEvent.toXterm(),
    applicationCursorKeys,
    _isMac,
    false, // macOptionIsMeta：默认关，与 VS Code 一致
  );
  return result.key;
}

/// 这个按键会不会打出一个普通字符（用于决定要不要让输入法接）。
bool isPlainCharacter(KeyEvent event) {
  final character = event.character;
  if (character == null || character.isEmpty) return false;
  final code = character.codeUnitAt(0);
  // 只认 ASCII 可打印；非 ASCII 走输入法。
  return code >= 0x20 && code < 0x7F;
}

bool get _isMac => false;

String? _printable(String? text) {
  if (text == null || text.isEmpty) return null;
  final code = text.codeUnitAt(0);
  // C0、DEL、C1，以及 AppKit 的功能键区。这些不是「打出来的字符」。
  if (code < 0x20 || (code >= 0x7F && code < 0xA0)) return null;
  if (code >= 0xF700 && code <= 0xF8FF) return null;
  return text;
}

// ---- DOM 的 code / key / keyCode ----
//
// Flutter SDK 自带 `kWebToPhysicalKey` / `kWebToLogicalKey`，把 DOM 的
// 名字映到 Flutter 的键；这里反查回去。

final Map<PhysicalKeyboardKey, String> _domCodes = () {
  final codes = <PhysicalKeyboardKey, String>{};
  kWebToPhysicalKey.forEach((name, key) => codes.putIfAbsent(key, () => name));
  codes[PhysicalKeyboardKey.escape] = 'Escape';
  return codes;
}();

/// DOM `key` 名字。
final Map<LogicalKeyboardKey, String> _domKeyNames = () {
  final names = <LogicalKeyboardKey, String>{};
  kWebToLogicalKey.forEach((name, key) => names.putIfAbsent(key, () => name));
  names[LogicalKeyboardKey.escape] = 'Escape';
  return names;
}();

/// 数字键盘要打的字符（DOM 把它们当 `key`）。
final Map<LogicalKeyboardKey, String> _numpadCharacters = {
  LogicalKeyboardKey.numpad0: '0',
  LogicalKeyboardKey.numpad1: '1',
  LogicalKeyboardKey.numpad2: '2',
  LogicalKeyboardKey.numpad3: '3',
  LogicalKeyboardKey.numpad4: '4',
  LogicalKeyboardKey.numpad5: '5',
  LogicalKeyboardKey.numpad6: '6',
  LogicalKeyboardKey.numpad7: '7',
  LogicalKeyboardKey.numpad8: '8',
  LogicalKeyboardKey.numpad9: '9',
  LogicalKeyboardKey.numpadAdd: '+',
  LogicalKeyboardKey.numpadSubtract: '-',
  LogicalKeyboardKey.numpadMultiply: '*',
  LogicalKeyboardKey.numpadDivide: '/',
  LogicalKeyboardKey.numpadDecimal: '.',
  LogicalKeyboardKey.numpadComma: ',',
  LogicalKeyboardKey.numpadEqual: '=',
};

/// 「不产出字符」的键的 keyCode。
const Map<String, int> _keyCodesByKey = {
  'Backspace': 8,
  'Tab': 9,
  'Enter': 13,
  'Shift': 16,
  'Control': 17,
  'Alt': 18,
  'Escape': 27,
  'PageUp': 33,
  'PageDown': 34,
  'End': 35,
  'Home': 36,
  'ArrowLeft': 37,
  'ArrowUp': 38,
  'ArrowRight': 39,
  'ArrowDown': 40,
  'Insert': 45,
  'Delete': 46,
};

/// 按 `code`（US 布局位置）查 keyCode。
final Map<String, int> _keyCodesByCode = () {
  final codes = <String, int>{
    'Space': 32,
    'NumpadEnter': 13,
    'Semicolon': 186,
    'Equal': 187,
    'Comma': 188,
    'Minus': 189,
    'Period': 190,
    'Slash': 191,
    'Backquote': 192,
    'BracketLeft': 219,
    'Backslash': 220,
    'BracketRight': 221,
    'Quote': 222,
  };
  for (var i = 0; i < 10; i++) {
    codes['Digit$i'] = 48 + i;
    codes['Numpad$i'] = 96 + i;
  }
  for (var i = 0; i < 26; i++) {
    codes['Key${String.fromCharCode(65 + i)}'] = 65 + i;
  }
  // F1–F24。
  for (var i = 1; i <= 24; i++) {
    codes['F$i'] = 111 + i;
  }
  return codes;
}();

/// DOM `code`：键在 US 键盘上的位置。
String domCodeOf(PhysicalKeyboardKey key) => _domCodes[key] ?? '';

/// DOM `key`：打出来的字符，或键的名字。
String domKeyOf(KeyEvent event, {required bool shiftKey}) {
  final logical = event.logicalKey;
  final modifier = switch (logical) {
    LogicalKeyboardKey.shiftLeft || LogicalKeyboardKey.shiftRight => 'Shift',
    LogicalKeyboardKey.controlLeft ||
    LogicalKeyboardKey.controlRight => 'Control',
    LogicalKeyboardKey.altLeft || LogicalKeyboardKey.altRight => 'Alt',
    LogicalKeyboardKey.metaLeft || LogicalKeyboardKey.metaRight => 'Meta',
    _ => null,
  };
  if (modifier != null) return modifier;

  final character = _printable(event.character);
  if (character != null) return character;

  final numpad = _numpadCharacters[logical];
  if (numpad != null) return numpad;

  final name = _domKeyNames[logical];
  if (name != null) return name;

  // 字母键在 Ctrl 组合下没有字符：用 logicalKey 的码点补上。
  if (logical.keyId & LogicalKeyboardKey.planeMask ==
      LogicalKeyboardKey.unicodePlane) {
    final s = String.fromCharCode(logical.keyId & LogicalKeyboardKey.valueMask);
    return shiftKey ? s.toUpperCase() : s;
  }
  return 'Unidentified';
}

/// DOM 的 legacy `keyCode`（Chromium 的形状）。
///
/// 顺序很重要：先按 `key` 查（功能键、方向键这类不产字符的），再按
/// logicalKey 推字母，最后按 `code` 查 US 布局。
int domKeyCodeOf({
  required String code,
  required String key,
  required LogicalKeyboardKey logicalKey,
}) {
  final byKey = _keyCodesByKey[key];
  if (byKey != null) return byKey;

  if (logicalKey.keyId & LogicalKeyboardKey.planeMask ==
      LogicalKeyboardKey.unicodePlane) {
    final c = logicalKey.keyId & LogicalKeyboardKey.valueMask;
    if (c >= 0x61 && c <= 0x7A) return c - 0x20; // a-z → A-Z
    if (c >= 0x41 && c <= 0x5A) return c;
  }
  return _keyCodesByCode[code] ?? 0;
}

/// 内核当前是不是 application cursor keys 模式。
///
/// `modes` 是 `Terminal` 的公开 getter；`applicationCursorKeysMode` 由
/// DECCKM（`CSI ? 1 h`）设置，vim / less 会切到它。切到之后方向键的
/// 编码从 `ESC [ A` 变成 `ESC O A`，用错了 vim 里方向键会变成乱码。
bool isApplicationCursorKeys(Terminal terminal) =>
    terminal.modes.applicationCursorKeysMode;
