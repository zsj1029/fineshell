/// 终端屏幕：把 xterm 内核的缓冲区画出来。
///
/// 这一版是**最小可用**的实现：按行取文本，用 TextPainter 画。够看输出、
/// 够敲命令、颜色与粗体正确。
///
/// 排版的两条关键规则（照 xterm.js 的做法）：
///
/// 1. **格子宽度由字体度量决定**，文字的每个字符都对到整格上——靠给每段
///    预设 letterSpacing 让它恰好占 `字数 × 格宽`。否则字体不是严格等宽时
///    （中英混排尤其明显），一行会越画越偏。
/// 2. **行高是整数个格子**，文字按基线对齐到格子里，而不是按上一段的高度
///    往下堆。
///
/// 升级路径（见 lib/terminal/README.md）：把每行的「背景 + 文字」录成
/// `ui.Picture` 并按行内容缓存，绘制时只重放脏行，滚动时复用。
library;

import 'package:bao_xterm/headless/public/terminal.dart';
import 'dart:math' as math;

import 'package:bao_xterm/typings/xterm.dart' as api;
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'terminal_controller.dart';
import 'terminal_ime.dart';
import 'terminal_keys.dart';
import 'terminal_paint_cache.dart';
import 'terminal_selection.dart';
import 'package:flutter/widgets.dart';

/// 终端配色。值与常见终端主题一致，可按需替换。
class TerminalPalette {
  const TerminalPalette({
    required this.background,
    required this.foreground,
    required this.cursor,
    required this.selection,
    required this.palette,
  });

  final Color background;
  final Color foreground;
  final Color cursor;
  final Color selection;

  /// 256 色表，索引 0..255。
  final List<Color> palette;

  Color paletteColor(int index) =>
      index >= 0 && index < palette.length ? palette[index] : foreground;

  /// 深色主题（VS Code 默认的风格）。
  ///
  /// 不能是 `const`：256 色表要由 [buildPalette] 补齐（16 基础 + 216 立方
  /// + 24 灰阶）。只写 16 个基础色的话，`\e[38;5;196m` 这类 256 色会越界
  /// 退回默认前景色——真彩色看着正常，但 TUI 程序里的颜色全错。
  static final dark = TerminalPalette.withCube(
    background: const Color(0xFF1E1E1E),
    foreground: const Color(0xFFCCCCCC),
    cursor: const Color(0xFFCCCCCC),
    selection: const Color(0x55264F78),
    base16: const [
      Color(0xFF000000), Color(0xFFCD3131), Color(0xFF0DBC79), Color(0xFFE5E510),
      Color(0xFF2472C8), Color(0xFFBC3FBC), Color(0xFF11A8CD), Color(0xFFE5E5E5),
      Color(0xFF666666), Color(0xFFF14C4C), Color(0xFF23D18B), Color(0xFFF5F543),
      Color(0xFF3B8EEA), Color(0xFFD670D6), Color(0xFF29B8DB), Color(0xFFFFFFFF),
    ],
  );

  factory TerminalPalette.withCube({
    required Color background,
    required Color foreground,
    required Color cursor,
    required Color selection,
    required List<Color> base16,
  }) => TerminalPalette(
    background: background,
    foreground: foreground,
    cursor: cursor,
    selection: selection,
    palette: buildPalette(base16),
  );
}

/// 按 xterm 的规则生成 256 色：16 个基础色 + 6×6×6 立方 + 24 级灰阶。
List<Color> buildPalette(List<Color> base16) {
  final colors = <Color>[...base16.take(16)];
  for (var r = 0; r < 6; r++) {
    for (var g = 0; g < 6; g++) {
      for (var b = 0; b < 6; b++) {
        int level(int v) => v == 0 ? 0 : 55 + v * 40;
        colors.add(Color.fromARGB(255, level(r), level(g), level(b)));
      }
    }
  }
  for (var i = 0; i < 24; i++) {
    final grey = 8 + i * 10;
    colors.add(Color.fromARGB(255, grey, grey, grey));
  }
  return colors;
}

/// 终端用的字体栈。窗口与 Web 上都能找到其中一个等宽字体。
/// 终端用的字体栈。
///
/// 第一项是**随应用打包**的 CascadiaMono（见 assets/fonts/README.md）。
/// 不能只写 `'monospace'`：Flutter 里那不是有效的字体族名，会静默回退到
/// 比例字体，一行的列就对不齐了。后面几个是桌面系统上常见的等宽字体，
/// 打包字体加载失败时兜底。
const List<String> terminalFontFallback = [
  'CascadiaMono',
  'Cascadia Mono',
  'Consolas',
  'Menlo',
  'DejaVu Sans Mono',
  'Liberation Mono',
];

/// 一段同样式的文字，合并相邻同一样式的格子用。
class TerminalRun {
  const TerminalRun(this.text, this.style, this.cells);

  final String text;
  final TextStyle style;

  /// 这一段占了多少格（宽字符算两格）。
  final int cells;
}

/// 字体度量：一个等宽字符的宽与一个格子的高。
class TerminalMetrics {
  const TerminalMetrics({required this.cellWidth, required this.cellHeight});

  final double cellWidth;
  final double cellHeight;

  /// 量出格子的宽与高。
  ///
  /// 宽度用一段字母取平均：等宽字体的每个字宽一样，多量几个能让亚像素
  /// 取整的误差平掉。高度**不能**用 `TextStyle.height` 去压——把行盒压到
  /// 字号大小会让字形上下被裁掉（汉字和 `g`、`Å` 这类字符尤其明显）。
  /// 这里让字体按自然行高排，再把量到的值作为格子高度。
  factory TerminalMetrics.measure({double fontSize = 14}) {
    const sample = 'Hamburgefonstiv';
    final style = terminalTextStyle(fontSize: fontSize);
    final widthPainter = TextPainter(
      text: TextSpan(text: sample, style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    // 用带上下伸部的字符量真实行高。
    final heightPainter = TextPainter(
      text: TextSpan(text: 'Hg', style: style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();

    final metrics = TerminalMetrics(
      cellWidth: widthPainter.width / sample.length,
      cellHeight: heightPainter.height,
    );
    widthPainter.dispose();
    heightPainter.dispose();
    return metrics;
  }
}

/// 终端的基准文字样式。
///
/// **不要设 `height`**：设成 1.0 会把行盒压到与字号等高，字形会被上下
/// 裁掉；设成大于 1 的值又会和格子高度算出两套值。留空表示「按字体的
/// 自然行高」，`TerminalMetrics` 量的就是这个值。
TextStyle terminalTextStyle({double fontSize = 14}) => TextStyle(
  fontFamily: terminalFontFallback.first,
  fontFamilyFallback: terminalFontFallback,
  fontSize: fontSize,
);

/// 把终端的一行解析成若干段。
class TerminalLinePainter {
  TerminalLinePainter({required this.palette, this.fontSize = 14});

  final TerminalPalette palette;
  final double fontSize;

  List<TerminalRun> runs(api.IBufferLine line, api.IBufferCell nullCell) {
    final runs = <TerminalRun>[];
    final buffer = StringBuffer();
    TextStyle? current;
    var cells = 0;

    void flush() {
      if (buffer.isEmpty) return;
      runs.add(TerminalRun(buffer.toString(), current!, cells));
      buffer.clear();
      cells = 0;
    }

    for (var x = 0; x < line.length; x++) {
      final cell = line.getCell(x, nullCell);
      if (cell == null) break;
      final width = cell.getWidth();
      // 宽字符的后半格：内核把它标成 width 0，跳过。
      if (width == 0) continue;
      var chars = cell.getChars();
      if (chars.isEmpty) chars = ' ';
      final style = styleOf(cell);
      if (current == null || !_sameStyle(current, style)) {
        flush();
        current = style;
      }
      buffer.write(chars);
      // 宽字符占两格：前面写字符，后面补一个空格，这样这一段的字数与
      // 格子数一致，letterSpacing 才能算对。
      if (width == 2) {
        buffer.write(' ');
        cells += 2;
      } else {
        cells += 1;
      }
    }
    flush();
    return runs;
  }

  TextStyle styleOf(api.IBufferCell cell) {
    var fg = _colorOf(cell, foreground: true);
    var bg = _colorOf(cell, foreground: false);

    if (cell.isInverse() != 0) {
      final swap = fg;
      fg = bg;
      bg = swap;
    }
    if (cell.isDim() != 0) {
      fg = fg.withValues(alpha: 0.6);
    }
    if (cell.isInvisible() != 0) {
      fg = bg;
    }

    return terminalTextStyle(fontSize: fontSize).copyWith(
      color: fg,
      backgroundColor: bg == palette.background ? null : bg,
      fontWeight: cell.isBold() != 0 ? FontWeight.w700 : null,
      fontStyle: cell.isItalic() != 0 ? FontStyle.italic : null,
      decoration: _decorationOf(cell),
    );
  }

  TextDecoration _decorationOf(api.IBufferCell cell) {
    var decoration = TextDecoration.none;
    if (cell.isUnderline() != 0) decoration = TextDecoration.underline;
    if (cell.isStrikethrough() != 0) {
      decoration = decoration == TextDecoration.none
          ? TextDecoration.lineThrough
          : TextDecoration.combine([decoration, TextDecoration.lineThrough]);
    }
    return decoration;
  }

  Color _colorOf(api.IBufferCell cell, {required bool foreground}) {
    final isDefault = foreground ? cell.isFgDefault() : cell.isBgDefault();
    if (isDefault) {
      return foreground ? palette.foreground : palette.background;
    }
    final isRgb = foreground ? cell.isFgRGB() : cell.isBgRGB();
    if (isRgb) {
      final value = foreground ? cell.getFgColor() : cell.getBgColor();
      return Color.fromARGB(
        255,
        (value >> 16) & 0xFF,
        (value >> 8) & 0xFF,
        value & 0xFF,
      );
    }
    final index = foreground ? cell.getFgColor() : cell.getBgColor();
    return palette.paletteColor(index);
  }

  static bool _sameStyle(TextStyle a, TextStyle b) =>
      a.color == b.color &&
      a.backgroundColor == b.backgroundColor &&
      a.fontWeight == b.fontWeight &&
      a.fontStyle == b.fontStyle &&
      a.decoration == b.decoration;
}

/// 终端屏幕组件。
///
/// 负责：绘制缓冲区、光标、光标闪烁、键盘输入、焦点。
/// 不负责：滚动条、选择、查找、链接（后续加）。
class TerminalScreen extends StatefulWidget {
  const TerminalScreen({
    required this.terminal,
    required this.onData,
    required this.onResize,
    this.palette,
    this.focusNode,
    this.fontSize = 14,
    super.key,
  });

  final Terminal terminal;

  /// 用户敲的字节（含控制序列），交给上层送到 agent。
  final void Function(String data) onData;

  /// 屏幕尺寸变了，需要调整终端的列数与行数。
  final void Function(int columns, int rows) onResize;

  final TerminalPalette? palette;
  final FocusNode? focusNode;
  final double fontSize;

  @override
  State<TerminalScreen> createState() => TerminalScreenState();
}

class TerminalScreenState extends State<TerminalScreen> {
  /// 屏幕四周的内边距。终端内容贴边会让第一行的字形上半被裁掉。
  static const EdgeInsets padding = EdgeInsets.all(6);

  late FocusNode _focus;
  bool _ownsFocus = false;

  late TerminalMetrics _metrics;

  /// 按行缓存：只有内容变了的行才重新排版。
  late final TerminalPainterCache _paintCache = TerminalPainterCache(
    painter: _painter,
    metrics: _metrics,
    palette: _palette,
  );

  /// 光标闪烁。
  bool _cursorVisible = true;
  bool _blinkScheduled = false;

  int _lastColumns = 0;
  int _lastRows = 0;

  api.IDisposable? _renderSubscription;

  /// 滚动、选择、剪贴板。
  late final TerminalController _controller = TerminalController(
    terminal: widget.terminal,
  );

  /// 拖动选择时的起点。
  TerminalSelection? _dragging;

  /// 中文输入法：组字中的内容显示在光标处。
  late final TerminalIme _ime = TerminalIme(
    onText: (text) => widget.onData(text),
    onComposition: (text) {
      if (!mounted) return;
      setState(() => _composing = text);
    },
  );

  String? _composing;

  TerminalPalette get _palette => widget.palette ?? TerminalPalette.dark;

  late TerminalLinePainter _painter;

  @override
  void initState() {
    super.initState();
    _focus = widget.focusNode ?? FocusNode();
    _ownsFocus = widget.focusNode == null;
    _focus.addListener(_onFocusChanged);
    _metrics = TerminalMetrics.measure(fontSize: widget.fontSize);
    _painter = TerminalLinePainter(palette: _palette, fontSize: widget.fontSize);
    // IEvent 是「调用即订阅」的函数，返回一个 IDisposable。
    _renderSubscription = widget.terminal.onRender((_) => _onRender());
    _scheduleBlink();
  }

  @override
  void dispose() {
    _renderSubscription?.dispose();
    _focus.removeListener(_onFocusChanged);
    _controller.dispose();
    _ime.dispose();
    _paintCache.dispose();
    if (_ownsFocus) _focus.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (!mounted) return;
    if (_focus.hasFocus) {
      _ime.attach(
        context: context,
        cursor: _cursorOffset(),
        cell: Size(_metrics.cellWidth, _metrics.cellHeight),
      );
    } else {
      _ime.detach();
      if (_composing != null) setState(() => _composing = null);
    }
    setState(() {});
  }

  /// 光标在屏幕上的位置（给输入法摆候选框）。
  Offset _cursorOffset() {
    final buffer = widget.terminal.buffer.active;
    return Offset(
      buffer.cursorX * _metrics.cellWidth,
      (buffer.cursorY + padding.top) * _metrics.cellHeight,
    );
  }

  void _onRender() {
    if (!mounted) return;
    // 粘在底部时跟着输出滚；用户往上翻看历史时不打扰。
    _controller.followOutput();
    if (_ime.attached) {
      _ime.updateGeometry(
        cursor: _cursorOffset(),
        cell: Size(_metrics.cellWidth, _metrics.cellHeight),
      );
    }
    setState(() {});
  }

  /// 光标闪烁：只在安静时闪，有输出时保持可见（和常见终端一致）。
  void _scheduleBlink() {
    if (_blinkScheduled) return;
    _blinkScheduled = true;
    Future<void>.delayed(const Duration(milliseconds: 600), () {
      _blinkScheduled = false;
      if (!mounted) return;
      setState(() => _cursorVisible = !_cursorVisible);
      _scheduleBlink();
    });
  }

  /// 把屏幕尺寸换算成列数行数，必要时让终端改大小。
  void _syncSize(BoxConstraints constraints) {
    final available = Size(
      constraints.maxWidth - padding.horizontal,
      constraints.maxHeight - padding.vertical,
    );
    final columns = (available.width / _metrics.cellWidth).floor().clamp(1, 1000);
    final rows = (available.height / _metrics.cellHeight).floor().clamp(1, 1000);
    if (columns == _lastColumns && rows == _lastRows) return;
    _lastColumns = columns;
    _lastRows = rows;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.terminal.resize(columns, rows);
      widget.onResize(columns, rows);
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    // Ctrl+Shift+C/V 是复制粘贴，交给 Shortcuts 处理。
    //
    // Focus 的 onKeyEvent **先于** Shortcuts 收到事件，不在这里让开的话
    // Ctrl+Shift+C 会被当成 Ctrl+C 发给终端（中断正在跑的命令），复制
    // 永远不触发。
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isMetaPressed) {
      if (keyboard.isShiftPressed) {
        final key = event.logicalKey;
        if (key == LogicalKeyboardKey.keyC ||
            key == LogicalKeyboardKey.keyV) {
          return KeyEventResult.ignored;
        }
      }
    }

    final data = translateKey(
      event,
      applicationCursorKeys: isApplicationCursorKeys(widget.terminal),
    );
    if (data == null) return KeyEventResult.ignored;
    widget.onData(data);
    return KeyEventResult.handled;
  }


  /// 滚动条占的宽度。
  static const double _scrollbarWidth = 10;

  /// 屏幕坐标 → 缓冲区绝对行与列。
  ///
  /// 按缓冲区绝对行记选区的起点，否则往上滚之后选区会跟着漂。
  TerminalSelection? _selectionAt(Offset position) {
    final column = (position.dx / _metrics.cellWidth).floor();
    final row = (position.dy / _metrics.cellHeight).floor();
    if (column < 0 || row < 0) return null;
    final buffer = widget.terminal.buffer.active;
    final absolute = buffer.viewportY + row;
    return TerminalSelection(
      startRow: absolute,
      startColumn: column,
      endRow: absolute,
      endColumn: column,
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        _syncSize(constraints);
        return Focus(
          focusNode: _focus,
          autofocus: true,
          onKeyEvent: _onKey,
          child: Shortcuts(
            shortcuts: const {
              // 终端里 Ctrl+C 是发中断，复制要让开：用 Ctrl+Shift+C/V。
              SingleActivator(
                LogicalKeyboardKey.keyC,
                control: true,
                shift: true,
              ): _CopyIntent(),
              SingleActivator(
                LogicalKeyboardKey.keyV,
                control: true,
                shift: true,
              ): _PasteIntent(),
              SingleActivator(LogicalKeyboardKey.keyC, meta: true, shift: true):
                  _CopyIntent(),
              SingleActivator(LogicalKeyboardKey.keyV, meta: true, shift: true):
                  _PasteIntent(),
            },
            child: Actions(
              actions: {
                _CopyIntent: CallbackAction<_CopyIntent>(
                  onInvoke: (_) {
                    unawaited(_controller.copySelection());
                    return null;
                  },
                ),
                _PasteIntent: CallbackAction<_PasteIntent>(
                  onInvoke: (_) {
                    unawaited(_controller.paste(widget.onData));
                    return null;
                  },
                ),
              },
              child: Listener(
                onPointerSignal: (event) {
                  if (event is! PointerScrollEvent) return;
                  // 滚轮：一格 3 行是常见手感。
                  _controller.scroll(event.scrollDelta.dy > 0 ? 3 : -3);
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _focus.requestFocus();
                    _controller.clearSelection();
                  },
                  onPanStart: (details) {
                    if (!_focus.hasFocus) _focus.requestFocus();
                    final selection = _selectionAt(details.localPosition);
                    if (selection == null) return;
                    _dragging = selection;
                    _controller.select(selection);
                  },
                  onPanUpdate: (details) {
                    final start = _dragging;
                    if (start == null) return;
                    final cell = _selectionAt(details.localPosition);
                    if (cell == null) return;
                    _dragging = start.copyWith(
                      endRow: cell.endRow,
                      endColumn: cell.endColumn,
                    );
                    _controller.select(_dragging);
                  },
                  onPanEnd: (_) {
                    _dragging = null;
                    final selection = _controller.selection;
                    final empty = selection == null ||
                        (selection.startRow == selection.endRow &&
                            selection.startColumn == selection.endColumn);
                    if (empty) {
                      _controller.clearSelection();
                    } else {
                      // 选中即复制：终端里这是最常见的期待。
                      unawaited(_controller.copySelection());
                    }
                  },
                  child: Container(
                    color: _palette.background,
                    padding: padding,
                    child: Row(
                      children: [
                        Expanded(
                          child: CustomPaint(
                            size: Size(
                              constraints.maxWidth -
                                  padding.horizontal -
                                  _scrollbarWidth,
                              constraints.maxHeight - padding.vertical,
                            ),
                            painter: _ScreenPainter(
                              terminal: widget.terminal,
                              painter: _painter,
                              metrics: _metrics,
                              cursorVisible: _cursorVisible && _focus.hasFocus,
                              palette: _palette,
                              cache: _paintCache,
                              selection: _controller.selection,
                              composing: _composing,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: _scrollbarWidth,
                          child: TerminalScrollbar(
                            controller: _controller,
                            terminal: widget.terminal,
                          ),
                        ),
                      ],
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

/// 复制选区。
class _CopyIntent extends Intent {
  const _CopyIntent();
}

/// 粘贴。
class _PasteIntent extends Intent {
  const _PasteIntent();
}

class _ScreenPainter extends CustomPainter {
  _ScreenPainter({
    required this.terminal,
    required this.painter,
    required this.metrics,
    required this.cursorVisible,
    required this.palette,
    required this.cache,
    this.selection,
    this.composing,
  });

  final Terminal terminal;

  /// 按行缓存（跨帧复用）。
  final TerminalPainterCache cache;

  /// 当前选区；画在文字下面。
  final TerminalSelection? selection;

  /// 输入法正在组字的内容（拼音、候选前），画在光标位置。
  final String? composing;
  final TerminalLinePainter painter;
  final TerminalMetrics metrics;
  final bool cursorVisible;
  final TerminalPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    final buffer = terminal.buffer.active;
    final top = buffer.viewportY;
    final rows = (size.height / metrics.cellHeight).floor();
    final columns = (size.width / metrics.cellWidth).floor();

    // 选区先画，压在文字下面。
    final selection = this.selection;
    if (selection != null) {
      final startRow = math.min(selection.startRow, selection.endRow) - top;
      final endRow = math.max(selection.startRow, selection.endRow) - top;
      final firstColumn = selection.startRow <= selection.endRow
          ? selection.startColumn
          : selection.endColumn;
      final lastColumn = selection.startRow <= selection.endRow
          ? selection.endColumn
          : selection.startColumn;
      final paint = Paint()..color = palette.selection;
      for (var row = math.max(0, startRow);
          row <= math.min(rows - 1, endRow);
          row++) {
        final from = row == startRow ? firstColumn : 0;
        final to = row == endRow ? lastColumn : columns;
        if (to <= from) continue;
        canvas.drawRect(
          Rect.fromLTWH(
            from * metrics.cellWidth,
            row * metrics.cellHeight,
            (to - from) * metrics.cellWidth,
            metrics.cellHeight,
          ),
          paint,
        );
      }
    }

    // 按行缓存：内容没变的行直接重放录好的 picture，只重新解析变了的
    // 行。全屏重绘的程序（htop、vim）和滚动都靠这个撑住帧率。
    cache.paint(
      canvas,
      size,
      terminal: terminal,
      rows: rows,
      columns: columns,
      top: top,
    );

    // 组字内容：画在光标位置，加下划线表明还没提交。
    final composing = this.composing;
    if (composing != null && composing.isNotEmpty) {
      final x = buffer.cursorX * metrics.cellWidth;
      final y = buffer.cursorY * metrics.cellHeight;
      // 光标下面的底色，让候选区看得清。
      final composer = TextPainter(
        text: TextSpan(
          text: composing,
          style: terminalTextStyle(fontSize: painter.fontSize).copyWith(
            color: palette.foreground,
            decoration: TextDecoration.underline,
            decorationColor: palette.cursor,
            backgroundColor: palette.background,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      canvas.drawRect(
        Rect.fromLTWH(
          x,
          y,
          composer.width + metrics.cellWidth,
          metrics.cellHeight,
        ),
        Paint()..color = palette.background,
      );
      final dy = (metrics.cellHeight - composer.height) / 2;
      composer.paint(canvas, Offset(x, y + dy));
      composer.dispose();
    }

    if (cursorVisible) {
      final x = buffer.cursorX * metrics.cellWidth;
      final y = buffer.cursorY * metrics.cellHeight;
      if (x >= 0 && y >= 0 && x < columns * metrics.cellWidth) {
        canvas.drawRect(
          Rect.fromLTWH(x, y, metrics.cellWidth, metrics.cellHeight),
          Paint()..color = palette.cursor.withValues(alpha: 0.75),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_ScreenPainter oldDelegate) =>
      oldDelegate.cursorVisible != cursorVisible ||
      oldDelegate.metrics != metrics ||
      oldDelegate.selection != selection ||
      oldDelegate.composing != composing ||
      !identical(oldDelegate.cache, cache);
}