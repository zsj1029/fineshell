// 给终端屏幕加：滚动、选择、复制、粘贴、查找。
//
// 单独成文件而不是继续堆在 terminal_screen.dart：那个文件负责「画」，
// 这里负责「交互」，两者变化的原因不同。
import 'dart:math' as math;

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'terminal_selection.dart';


/// 终端视图的控制器：滚动、选择、剪贴板。
class TerminalController extends ChangeNotifier {
  TerminalController({required this.terminal});

  final Terminal terminal;

  /// 选区（按屏幕行列，不是缓冲区行）。
  TerminalSelection? _selection;

  TerminalSelection? get selection => _selection;

  /// 滚动到某一屏位置之前记下的偏移，用于「有输出时粘在底部」。
  bool _pinnedToBottom = true;

  bool get pinnedToBottom => _pinnedToBottom;

  /// 滚轮：正数往下。
  void scroll(int lines) {
    final buffer = terminal.buffer.active;
    final before = buffer.viewportY;
    terminal.scrollLines(lines);
    if (terminal.buffer.active.viewportY == before) {
      // 已经在头/尾，滚动无效。
      return;
    }
    _pinnedToBottom = terminal.buffer.active.viewportY >= buffer.baseY;
    _selection = null;
    notifyListeners();
  }

  void scrollToBottom() {
    terminal.scrollToBottom();
    _pinnedToBottom = true;
    _selection = null;
    notifyListeners();
  }

  /// 有输出时如果粘在底部，就跟着滚。
  void followOutput() {
    if (!_pinnedToBottom) return;
    terminal.scrollToBottom();
  }

  void select(TerminalSelection? selection) {
    _selection = selection;
    notifyListeners();
  }

  void clearSelection() {
    if (_selection == null) return;
    _selection = null;
    notifyListeners();
  }

  /// 选中区域转成文本。
  ///
  /// 语义照 xterm.js 的 `SelectionModel`：先把起点终点**按行列顺序归一化**
  /// （行优先，同行再比列），然后首行取「起点列 → 行尾」，末行取
  /// 「行首 → 终点列」，中间整行。
  ///
  /// 注意列的归属**跟着它所在的行**，不随拖动方向翻转：从 "beta" 第 2 列
  /// 往左上拖到 "alpha" 第 3 列，得到的是 `alpha[3..]` + `beta[..2]`。
  /// 直观上有点反直觉，但这是终端里的通行行为，和 VS Code 一致。
  String selectedText() {
    final selection = _selection;
    if (selection == null) return '';
    final buffer = terminal.buffer.active;

    // 归一化：哪一端在前。
    final startsFirst = selection.startRow < selection.endRow ||
        (selection.startRow == selection.endRow &&
            selection.startColumn <= selection.endColumn);
    final firstRow = startsFirst ? selection.startRow : selection.endRow;
    final firstColumn = startsFirst ? selection.startColumn : selection.endColumn;
    final lastRow = startsFirst ? selection.endRow : selection.startRow;
    final lastColumn = startsFirst ? selection.endColumn : selection.startColumn;

    final lines = <String>[];
    for (var row = firstRow; row <= lastRow; row++) {
      final line = buffer.getLine(row);
      if (line == null) continue;
      final text = line.translateToString(false);

      final from = row == firstRow ? firstColumn : 0;
      final to = row == lastRow ? lastColumn : text.length;

      final start = math.min(math.max(from, 0), text.length);
      final end = math.min(math.max(to, start), text.length);
      lines.add(text.substring(start, end));
    }
    return lines.join('\n');
  }

  Future<void> copySelection() async {
    final text = selectedText();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
  }

  /// 粘贴：把剪贴板内容送进终端。
  ///
  /// 多行内容先包进括号粘贴序列（`ESC[200~` / `ESC[201~`），让支持它的
  /// shell 当成一次粘贴而不是多条命令——否则粘贴一段脚本会逐行执行。
  Future<void> paste(void Function(String data) send) async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text == null || text.isEmpty) return;
    final buffer = terminal.buffer.active;
    final multiline = text.contains('\n');
    if (multiline && !buffer.type.contains('alternate')) {
      // 普通屏幕：多行粘贴有风险（可能执行多条命令），加括号包裹。
      // 是否生效由 shell 的括号粘贴模式决定，不生效时退化成普通粘贴。
      send('\x1b[200~$text\x1b[201~');
    } else {
      send(text);
    }
  }
}

/// 滚动条：叠在终端右侧。
class TerminalScrollbar extends StatelessWidget {
  const TerminalScrollbar({
    required this.controller,
    required this.terminal,
    super.key,
  });

  final TerminalController controller;
  final Terminal terminal;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final buffer = terminal.buffer.active;
        // 备用屏幕（vim 之类）没有回滚，不显示滚动条。
        if (buffer.type.contains('alternate')) {
          return const SizedBox.shrink();
        }
        final total = buffer.baseY + 1;
        if (total <= 1) return const SizedBox.shrink();

        final visibleFraction = (1 / total).clamp(0.05, 1.0);
        final topFraction = buffer.viewportY / total;

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onVerticalDragUpdate: (details) {
            // 按拖动比例换算成行。
            final delta = (details.delta.dy / 40 * total).round();
            if (delta != 0) controller.scroll(delta);
          },
          child: Container(
            width: 10,
            color: const Color(0x11000000),
            child: Align(
              alignment: Alignment.topCenter,
              child: FractionallySizedBox(
                heightFactor: visibleFraction,
                child: Padding(
                  padding: EdgeInsets.only(
                    top: 0,
                    bottom: 0,
                  ),
                  child: Transform.translate(
                    offset: Offset(0, topFraction * 400),
                    child: Container(
                      margin: const EdgeInsets.symmetric(
                        horizontal: 3,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0x66FFFFFF),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
