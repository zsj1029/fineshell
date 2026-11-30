/// 终端右侧的缩略图 + 滚动条。
///
/// 结构照 BaoCode `chat/widgets/chat_minimap.dart`：
///   取样（一行 = 布局高 × `_scale` 的笔画）→ 256px 瓦片缓存成图片
///   → 视口「玻璃」与视口外压暗 → 命令黄条画在最上层（`_userMark`）
///   → 指针吸附 `_snapReach` 内的黄条，在左侧弹出该命令上下各 10 行。
///
/// 与 BaoCode 的差别（按用户要求）：它是「玻璃居中、内容在下面平移」；
/// 这里是**滚条式**——整段内容按一列映射：
///
/// - 内容少时**贴底**，随输出增加往上长（终端是从下往上长出来的）；
/// - 内容多时整段压进一列，滑块跟着视口走、拖动时跟手。
library;

import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:bao_xterm/typings/xterm.dart' as api;
import 'package:flutter/widgets.dart';

import '../ui/theme_colors.dart';
import 'terminal_controller.dart';

/// BaoCode 的 `_scale`：布局像素 → 缩略图像素的缩放。
const _scale = 0.14;

/// 一笔的粗细（BaoCode 的 `_stroke`）。

/// 用户标记的粗细（BaoCode 的 `_userMark`）。
const _userMark = 3.0;

/// 指针离标记多近算「指着它」（BaoCode 的 `_snapReach`）。
const _snapReach = 26.0;

const _tile = 256.0;
const _maxTiles = 24;

/// 设备的像素比（瓦片按它渲染，避免发虚）。
double _pixelRatio() =>
    ui.PlatformDispatcher.instance.views.first.devicePixelRatio;

class TerminalMinimap extends StatefulWidget {
  const TerminalMinimap({
    required this.controller,
    required this.terminal,
    required this.commandLines,
    required this.background,
    super.key,
  });

  final TerminalController controller;
  final Terminal terminal;

  /// 用户提交过命令的行：缓冲区绝对行 → 当时的行文字。
  /// 行号会因回滚裁剪/折行漂移，绘制前按文字找回真实行。
  final Map<int, String> commandLines;

  /// 终端背景色：缩略图用它压暗底色。
  final Color background;

  @override
  State<TerminalMinimap> createState() => _TerminalMinimapState();
}

class _TerminalMinimapState extends State<TerminalMinimap> {
  /// 瓦片缓存：索引 → 图片。索引是「内容坐标」里的 256px 段。
  final SplayTreeMap<int, ui.Image> _tiles = SplayTreeMap<int, ui.Image>();

  /// 瓦片按什么画的：行数、列数、宽度、像素比、内容偏移。变了就重画。
  (int, int, int, int, int)? _tileLook;

  bool _hover = false;
  bool _dragging = false;
  double _dragPixels = 0;

  int? _hoverLine;
  double _pointerY = 0;

  @override
  void dispose() {
    _dropTiles();
    super.dispose();
  }

  /// 把记录的（行号 → 文字）解析成「现在」的行号。
  ///
  /// 先看原行号是否还对得上；对不上就上下各找 120 行，按文字匹配。
  /// 只是找不回来的（被裁剪掉了）就保留原行号。
  Iterable<int> _resolveMarks(api.IBuffer buffer) sync* {
    String norm(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();
    for (final entry in widget.commandLines.entries) {
      final needle = norm(entry.value);
      bool same(int y) {
        if (y < 0 || y >= buffer.length) return false;
        final text = buffer.getLine(y)?.translateToString(true) ?? '';
        if (text.isEmpty) return false;
        final n = norm(text);
        return n.endsWith(needle) || (needle.length > 8 && n.contains(needle));
      }

      var line = entry.key;
      if (!same(line)) {
        var found = false;
        for (var d = 1; d <= 120 && !found; d++) {
          for (final y in [line - d, line + d]) {
            if (same(y)) {
              line = y;
              found = true;
              break;
            }
          }
        }
      }
      yield line;
    }
  }

  void _dropTiles() {
    for (final image in _tiles.values) {
      image.dispose();
    }
    _tiles.clear();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final buffer = widget.terminal.buffer.active;
        if (buffer.type.contains('alternate')) {
          return const SizedBox.shrink();
        }
        final maxScroll = buffer.baseY;
        final rows = widget.terminal.rows;
        if (maxScroll <= 0 || rows <= 0) return const SizedBox.shrink();

        return LayoutBuilder(
          builder: (context, constraints) {
            final height = constraints.maxHeight;
            if (height <= 0) return const SizedBox.shrink();

            final total = maxScroll + rows;
            // 一行在缩略图里的高度：自然缩放（屏上一行 × 0.14）与
            // 「整段压进一列」取小的那个。
            final naturalStep = (height / rows) * _scale;
            final step = math.min(naturalStep, height / total);
            final contentHeight = total * step;
            // 内容少：贴底，随输出往上长；内容多：正好铺满一列。
            final bottom = math.max(0.0, height - contentHeight);

            final glassTop = (bottom + buffer.viewportY * step).clamp(
              0.0,
              height,
            );
            final glassHeight = math.max(
              8.0,
              math.min(rows * step, height - glassTop),
            );

            // 按文字找回命令行现在真正的行（行号可能已经漂了）。
            final resolved = _resolveMarks(buffer);
            final marks = [
              for (final line in resolved)
                if (line >= 0 && line < total)
                  (line: line, y: bottom + line * step),
            ];
            final visibleMarks = [
              for (final mark in marks)
                if (mark.y >= -4 && mark.y <= height + 4) mark,
            ];

            // 预览卡片：贴在缩略图左侧、跟着鼠标。靠近底下时改成**向上展开**，
            // 否则卡片下半截被终端底边裁掉，只剩命令上面的内容（踩过）。
            const peekWidth = 440.0;
            const peekEstimate = 360.0; // 21 行 × 16px + 内边距
            final nearBottom = _pointerY + peekEstimate / 2 > height;
            final peek = _hoverLine == null
                ? null
                : nearBottom
                ? Positioned(
                    left: -(peekWidth + 12),
                    bottom: (height - _pointerY + 12).clamp(0.0, height - 40),
                    width: peekWidth,
                    child: TerminalPeek(
                      terminal: widget.terminal,
                      line: _hoverLine,
                    ),
                  )
                : Positioned(
                    left: -(peekWidth + 12),
                    top: (_pointerY + 12).clamp(
                      0.0,
                      math.max(0.0, height - 40),
                    ),
                    width: peekWidth,
                    child: TerminalPeek(
                      terminal: widget.terminal,
                      line: _hoverLine,
                    ),
                  );

            return Stack(
              clipBehavior: Clip.none,
              children: [
                MouseRegion(
                  onEnter: (_) => setState(() => _hover = true),
                  onHover: (event) {
                    final y = event.localPosition.dy;
                    int? nearest;
                    var best = _snapReach;
                    for (final mark in visibleMarks) {
                      final distance = (mark.y - y).abs();
                      if (distance < best) {
                        best = distance;
                        nearest = mark.line;
                      }
                    }
                    if (nearest != _hoverLine || y != _pointerY) {
                      setState(() {
                        _hoverLine = nearest;
                        _pointerY = y;
                      });
                    }
                  },
                  onExit: (_) {
                    setState(() {
                      _hover = false;
                      _hoverLine = null;
                    });
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onVerticalDragStart: (_) {
                      _dragPixels = 0;
                      setState(() => _dragging = true);
                    },
                    onVerticalDragEnd: (_) => setState(() => _dragging = false),
                    onVerticalDragUpdate: (details) {
                      // 拖动 = 按比例滚：一步走多少行由 step 决定。
                      _dragPixels += details.delta.dy;
                      final lines = (_dragPixels / step).round();
                      if (lines != 0) {
                        widget.controller.scroll(lines);
                        _dragPixels -= lines * step;
                      }
                    },
                    onTapDown: (details) {
                      // 点一下：视口中心移到点上。
                      final line = ((details.localPosition.dy - bottom) / step)
                          .round();
                      widget.controller.scroll(
                        line - rows ~/ 2 - buffer.viewportY,
                      );
                    },
                    child: CustomPaint(
                      painter: _MinimapPainter(
                        terminal: widget.terminal,
                        tiles: _tiles,
                        background: widget.background,
                        commandLines: resolved.toSet(),
                        step: step,
                        bottom: bottom,
                        glassTop: glassTop,
                        glassHeight: glassHeight,
                        hoverLine: _hoverLine,
                        active: _hover || _dragging,
                        look: _tileLook,
                        onLook: (look) => _tileLook = look,
                        dropTiles: _dropTiles,
                      ),
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
                ?peek,
              ],
            );
          },
        );
      },
    );
  }
}

/// 缩略图绘制：瓦片（笔画）+ 视口玻璃 + 压暗 + 命令标记。
class _MinimapPainter extends CustomPainter {
  _MinimapPainter({
    required this.terminal,
    required this.tiles,
    required this.background,
    required this.commandLines,
    required this.step,
    required this.bottom,
    required this.glassTop,
    required this.glassHeight,
    required this.hoverLine,
    required this.active,
    required this.look,
    required this.onLook,
    required this.dropTiles,
  });

  final Terminal terminal;
  final SplayTreeMap<int, ui.Image> tiles;
  final Color background;
  final Set<int> commandLines;
  final double step;
  final double bottom;
  final double glassTop;
  final double glassHeight;
  final int? hoverLine;
  final bool active;
  final (int, int, int, int, int)? look;
  final void Function((int, int, int, int, int)) onLook;
  final void Function() dropTiles;

  static const _command = Color(0xFFE5C07B);

  @override
  void paint(Canvas canvas, Size size) {
    final buffer = terminal.buffer.active;
    final total = buffer.baseY + terminal.rows;
    if (total <= 0 || size.height <= 0) return;

    // 缓存键：行数（新输出要出现在瓦片上）、列数、宽度、像素比、量化后的
    // 缩放。取样只读行长度，重画一块瓦片很便宜；之前卡在每像素
    // translateToString。
    final lookKey = (
      // 行数每 4 行一档：输出不断时不必每帧重建所有瓦片，最多差 4 行的显示。
      (buffer.length / 4).floor(),
      terminal.cols,
      size.width.round(),
      (_pixelRatio() * 100).round(),
      (step * 4).round(),
    );
    if (look != lookKey) {
      onLook(lookKey);
      dropTiles();
    }

    // 底色：缩略图有自己的底，笔画才看得清。
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = background.withValues(alpha: 0.85),
    );

    _placeTiles(canvas, size);

    // 视口外压暗。
    final dim = Paint()..color = background.withValues(alpha: 0.62);
    canvas.drawRect(Rect.fromLTWH(0, 0, size.width, glassTop), dim);
    canvas.drawRect(
      Rect.fromLTWH(
        0,
        glassTop + glassHeight,
        size.width,
        math.max(0, size.height - glassTop - glassHeight),
      ),
      dim,
    );

    // 玻璃：圆角胶囊 + 很淡的底 + 细边框（BaoCode 的 `_paintGlassBody`）。
    final glass = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        0.5,
        glassTop,
        size.width - 1,
        math.max(1, math.min(glassHeight, size.height - glassTop) - 1),
      ),
      Radius.circular(math.min(4, glassHeight / 2)),
    );
    canvas.drawRRect(
      glass,
      Paint()..color = const Color(0xFFFFFFFF).withValues(alpha: 0.05),
    );
    canvas.drawRRect(
      glass,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = const Color(0xFFFFFFFF)
            .withValues(alpha: active ? 0.4 : 0.18),
    );

    // 命令标记：整行圆角黄条，画在最上层、不随视口压暗。
    for (final line in commandLines) {
      if (line < 0 || line >= total) continue;
      final y = bottom + line * step;
      if (y < -4 || y > size.height + 4) continue;
      final lit = line == hoverLine;
      final thickness = lit ? _userMark + 2 : _userMark;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(
            1,
            y - thickness / 2,
            size.width - 1,
            y + thickness / 2,
          ),
          Radius.circular(thickness / 2),
        ),
        Paint()..color = _command.withValues(alpha: lit ? 1 : 0.8),
      );
    }
  }

  void _placeTiles(Canvas canvas, Size size) {
    // 内容坐标 = 缩略图 y - bottom；瓦片按 256px 分段。
    final from = math.max(0, ((-bottom) / _tile).floor());
    final to = ((size.height - bottom) / _tile).ceil();
    for (var index = from; index < to; index++) {
      final image = tiles[index] ??= _drawTile(index, size);
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        Rect.fromLTWH(0, bottom + index * _tile, size.width, _tile),
        Paint()..filterQuality = FilterQuality.low,
      );
    }
    _evictTiles((size.height - bottom) / 2 / _tile);
  }

  /// 一块瓦片：逐像素行取一行终端内容，画一条按文字长度定宽的笔画。
  ///
  /// 内容被压得很密时（step < 1px）也只在每像素画一条，既不会糊成实心，
  /// 也不会为几千行各建一条。
  ui.Image _drawTile(int index, Size size) {
    final buffer = terminal.buffer.active;
    final cols = math.max(1, terminal.cols);
    final ratio = _pixelRatio();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(ratio);
    canvas.clipRect(Rect.fromLTWH(0, 0, size.width, _tile));

    final top = index * _tile;
    final strong = Paint()
      ..color = const Color(0xFFFFFFFF).withValues(alpha: 0.30);
    final faint = Paint()
      ..color = const Color(0xFFFFFFFF).withValues(alpha: 0.15);

    for (var p = 0; p < _tile; p++) {
      // 瓦片局部坐标 p 就是内容坐标（贴底量已经体现在瓦片的放置位置上）。
      final line = ((top + p) / step).floor();
      if (line < 0) continue;
      if (line >= buffer.length) break;
      if (commandLines.contains(line)) continue; // 黄条代表这一行
      // 只要长度：translateToString 每像素一行会把输出时的一帧拖到几十毫秒。
      // `IBufferLine.length` 是整行单元格数（等于终端列数），跟内容多少
      // 无关——用它画出来每根都一样宽。要按去掉行尾空白后的文字长度。
      final text = buffer.getLine(line)?.translateToString(true) ?? '';
      if (text.isEmpty) continue;
      // 按「常见行宽」归一化，长短差异才看得出来。
      final fraction = (text.length / math.min(cols, 100)).clamp(0.03, 1.0);
      final width = math.max(1.0, (size.width - 6) * fraction);
      canvas.drawRect(
        Rect.fromLTWH(2, p.toDouble(), width, 1.4),
        fraction > 0.5 ? strong : faint,
      );
    }

    final picture = recorder.endRecording();
    final image = picture.toImageSync(
      (size.width * ratio).ceil(),
      (_tile * ratio).ceil(),
    );
    picture.dispose();
    return image;
  }

  void _evictTiles(double middle) {
    if (tiles.length <= _maxTiles) return;
    final far = tiles.keys.toList()
      ..sort((a, b) => (b - middle).abs().compareTo((a - middle).abs()));
    for (final index in far.take(tiles.length - _maxTiles)) {
      tiles.remove(index)?.dispose();
    }
  }

  @override
  bool shouldRepaint(_MinimapPainter oldDelegate) => true;
}

/// 指针停在命令标记上时的预览：那条命令上下各 10 行，填满卡片。
class TerminalPeek extends StatelessWidget {
  const TerminalPeek({required this.terminal, required this.line, super.key});

  final Terminal terminal;
  final int? line;

  @override
  Widget build(BuildContext context) {
    final hovered = line;
    if (hovered == null) return const SizedBox.shrink();
    final buffer = terminal.buffer.active;
    final total = buffer.baseY + terminal.rows;
    // 上下各 5 行：再多的话，超宽的行会把卡片撑得很长，命令反而看不见。
    final from = math.max(0, hovered - 5);
    final to = math.min(total - 1, hovered + 5);
    // 那条命令本身用暖黄色加粗，其余上下文的行用普通前景色。
    final spans = <TextSpan>[];
    for (var y = from; y <= to; y++) {
      final raw = buffer.getLine(y)?.translateToString(true) ?? '';
      // 太宽的行截断：预览卡片不能被一行输出撑开。
      // 按卡片宽度截断（440px、11.5px 等宽字约 60 列），一行只占一行。
      final text = raw.length > 56 ? '${raw.substring(0, 56)}…' : raw;
      if (y == hovered) {
        spans.add(
          TextSpan(
            text: '▸ $text',
            style: const TextStyle(
              color: Color(0xFFE5C07B),
              fontWeight: FontWeight.w600,
            ),
          ),
        );
      } else {
        spans.add(TextSpan(text: '  $text'));
      }
      if (y != to) spans.add(const TextSpan(text: '\n'));
    }
    // 松约束下按内容收缩：宽度跟内容（最多 440），高度跟行数。
    return IgnorePointer(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 440),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        decoration: BoxDecoration(
          color: themeColors['editorWidget.background'],
          border: Border.all(color: themeColors['widget.border']),
          borderRadius: BorderRadius.circular(4),
          boxShadow: const [
            BoxShadow(
              color: Color(0x66000000),
              blurRadius: 12,
              offset: Offset(0, 3),
            ),
          ],
        ),
        child: Text.rich(
          TextSpan(children: spans),
          maxLines: 21,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: 'CascadiaMono',
            fontSize: 11.5,
            height: 1.4,
            color: themeColors['foreground'],
          ),
        ),
      ),
    );
  }
}
