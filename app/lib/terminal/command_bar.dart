/// 终端底部的命令输入栏（FinalShell 的「命令输入」）。
///
/// 在这里写一整行，回车把它连同换行一次送到远端，不必逐字经过终端光标。
/// 按钮与颜色用 BaoCode 移植来的组件（lib/ui/）。
library;

import 'dart:async' show unawaited;

import 'package:flutter/services.dart'
    show KeyDownEvent, KeyEvent, KeyRepeatEvent, LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../ui/codicons.dart';
import '../ui/ide_button.dart';
import '../ui/theme_colors.dart';

class CommandBar extends StatefulWidget {
  const CommandBar({
    required this.onSubmit,
    this.terminalFocus,
    this.maxHistory = 200,
    super.key,
  });

  /// 发出一行：末尾已带 `\r`，原样写给终端。
  final void Function(String line) onSubmit;

  /// Esc 时把焦点还给终端。
  final FocusNode? terminalFocus;

  /// 历史最多保留几条（本次连接内有效，不落盘）。
  final int maxHistory;

  @override
  State<CommandBar> createState() => _CommandBarState();
}

class _CommandBarState extends State<CommandBar> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();

  /// 旧到新。
  final List<String> _history = [];

  /// 正在用 ↑↓ 翻看的位置；null 表示在编辑新行。
  int? _browsing;

  /// 进入翻看前正在输入的内容，按 ↓ 回到最新时恢复。
  String _draft = '';

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    final command = _text.text;
    widget.onSubmit('$command\r');
    if (command.isNotEmpty && (_history.isEmpty || _history.last != command)) {
      _history.add(command);
      if (_history.length > widget.maxHistory) {
        _history.removeAt(0);
      }
    }
    _text.clear();
    _browsing = null;
    _draft = '';
    // 连续输入多条命令时焦点留在这里。
    _focus.requestFocus();
  }

  void _showAt(int index) {
    final value = _history[index];
    _text.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      widget.terminalFocus?.requestFocus();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      if (_history.isEmpty) return KeyEventResult.handled;
      if (_browsing == null) {
        _draft = _text.text;
        _browsing = _history.length - 1;
      } else if (_browsing! > 0) {
        _browsing = _browsing! - 1;
      }
      _showAt(_browsing!);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      final index = _browsing;
      if (index == null) return KeyEventResult.ignored;
      if (index < _history.length - 1) {
        _browsing = index + 1;
        _showAt(_browsing!);
      } else {
        _browsing = null;
        _text.value = TextEditingValue(
          text: _draft,
          selection: TextSelection.collapsed(offset: _draft.length),
        );
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _openHistory(Rect anchor) async {
    if (_history.isEmpty) return;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    // 最新的在上面；最多列 50 条，免得菜单太长。
    final recent = _history.reversed.take(50).toList();
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(anchor, Offset.zero & overlay.size),
      items: [
        for (final command in recent)
          PopupMenuItem<String>(
            value: command,
            height: 28,
            child: Text(
              command,
              style: TextStyle(
                fontFamily: 'CascadiaMono',
                fontSize: 12,
                color: themeColors['menu.foreground'],
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    );
    if (picked == null || !mounted) return;
    _text.value = TextEditingValue(
      text: picked,
      selection: TextSelection.collapsed(offset: picked.length),
    );
    _browsing = null;
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: themeColors['editor.background'],
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: Focus(
              onKeyEvent: _onKey,
              child: TextField(
                controller: _text,
                focusNode: _focus,
                onSubmitted: (_) => _submit(),
                style: TextStyle(
                  fontFamily: 'CascadiaMono',
                  fontSize: 13,
                  color: themeColors['input.foreground'],
                ),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: '输入命令，回车发送（↑↓ 翻历史，Esc 回到终端）',
                  hintStyle: TextStyle(
                    fontSize: 12,
                    color: themeColors['input.placeholderForeground'],
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  filled: true,
                  fillColor: themeColors['input.background'],
                  border: _border(themeColors['input.border']),
                  enabledBorder: _border(themeColors['input.border']),
                  focusedBorder: _border(themeColors['focusBorder']),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _HistoryButton(onPressed: _openHistory),
          const SizedBox(width: 6),
          IdeButton(label: '发送', icon: Codicons.send, onPressed: _submit),
        ],
      ),
    );
  }

  static OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(4),
    borderSide: BorderSide(color: color),
  );
}

/// 「历史」按钮：点开后弹出菜单；它要拿到自己的位置才能把菜单摆在上方。
class _HistoryButton extends StatelessWidget {
  const _HistoryButton({required this.onPressed});

  final Future<void> Function(Rect anchor) onPressed;

  @override
  Widget build(BuildContext context) {
    return Builder(
      builder: (context) => IdeButton(
        label: '历史',
        icon: Codicons.history,
        secondary: true,
        onPressed: () {
          final box = context.findRenderObject()! as RenderBox;
          unawaited(onPressed(box.localToGlobal(Offset.zero) & box.size));
        },
      ),
    );
  }
}
