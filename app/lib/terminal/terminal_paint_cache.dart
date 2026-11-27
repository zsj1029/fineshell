/// 按行缓存终端画面。
///
/// ## 为什么需要
///
/// 最直白的画法是每帧遍历所有可见行、逐格取样式、建 TextPainter 排版。
/// 40 行 × 120 列 × 60 fps = 每秒 28.8 万次格子解析——`htop`、`vim`
/// 这类全屏重绘的程序会把帧时间吃到几毫秒，滚动时明显掉帧。
///
/// ## 做法
///
/// 照 BaoCode 文档里描述的 xterm.js WebGL 渲染器的思路，但不用脏标记
/// （xterm 的缓冲区没有逐行版本号）：
///
/// 1. 每行算一个**内容指纹**（格子文字 + 颜色 + 样式的哈希）；
/// 2. 指纹没变就复用上一帧录好的 `ui.Picture`，只 `canvas.drawPicture`；
/// 3. 变了才重新解析这一行、重录一份 Picture。
///
/// 光标单独画，不进缓存——它每 600 ms 闪一次，进缓存就得整行重录。
///
/// 缓存按「缓冲区行号」而不是「屏幕行号」索引：滚动时整屏内容不变，
/// 只是行号平移，这样滚动完全不触发重录。
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:bao_xterm/typings/xterm.dart' as api;
import 'package:flutter/widgets.dart';

import 'terminal_screen.dart';

/// 一行缓存下来的绘制结果。
class _LineCache {
  _LineCache({required this.picture, required this.hash, required this.width});

  final ui.Picture picture;

  /// 内容指纹。
  final int hash;

  /// 这一行画出来的宽度（背景块要对齐到列，用得上）。
  final double width;
}

/// 终端画面缓存。
class TerminalPainterCache {
  TerminalPainterCache({
    required this.painter,
    required this.metrics,
    required this.palette,
  });

  final TerminalLinePainter painter;
  final TerminalMetrics metrics;
  final TerminalPalette palette;

  /// 缓冲区行号 → 缓存。
  final Map<int, _LineCache> _lines = {};

  /// 上次用的列数。变了就全清——换行宽度会改变每一行的排布。
  int _columns = 0;

  int get cachedLines => _lines.length;

  /// 清空缓存（主题、字体、尺寸变化时）。
  void clear() {
    for (final line in _lines.values) {
      line.picture.dispose();
    }
    _lines.clear();
    _columns = 0;
  }

  /// 画一屏。
  void paint(
    Canvas canvas,
    Size size, {
    required Terminal terminal,
    required int rows,
    required int columns,
    required int top,
  }) {
    if (columns != _columns) {
      clear();
      _columns = columns;
    }

    final buffer = terminal.buffer.active;
    final nullCell = buffer.getNullCell();

    for (var row = 0; row < rows; row++) {
      final lineIndex = top + row;
      final line = buffer.getLine(lineIndex);
      final y = row * metrics.cellHeight;

      if (line == null) {
        // 超出缓冲区的情况（刚 resize 时）：画一条空白，并清掉这一行的缓存。
        _disposeAt(lineIndex);
        continue;
      }

      final hash = _hashOf(line, nullCell);
      final cached = _lines[lineIndex];

      if (cached != null && cached.hash == hash) {
        canvas.save();
        canvas.translate(0, y);
        canvas.drawPicture(cached.picture);
        canvas.restore();
        continue;
      }

      // 内容变了：重录这一行。
      final recorder = ui.PictureRecorder();
      final lineCanvas = Canvas(recorder);
      final width = _recordLine(lineCanvas, line, nullCell, columns);

      cached?.picture.dispose();
      _lines[lineIndex] = _LineCache(
        picture: recorder.endRecording(),
        hash: hash,
        width: width,
      );

      canvas.save();
      canvas.translate(0, y);
      canvas.drawPicture(_lines[lineIndex]!.picture);
      canvas.restore();
    }

    // 缓冲区变短时清掉越界的缓存，避免无限增长。
    if (_lines.length > rows * 3) {
      final keep = {for (var row = 0; row < rows; row++) top + row};
      _lines.removeWhere((lineIndex, entry) {
        if (keep.contains(lineIndex)) return false;
        entry.picture.dispose();
        return true;
      });
    }
  }

  void _disposeAt(int lineIndex) {
    final entry = _lines.remove(lineIndex);
    entry?.picture.dispose();
  }

  /// 把一行录进 canvas，返回这一行占的宽度。
  double _recordLine(
    Canvas canvas,
    api.IBufferLine line,
    api.IBufferCell nullCell,
    int columns,
  ) {
    final runs = painter.runs(line, nullCell);
    var column = 0;
    for (final run in runs) {
      if (column >= columns) break;
      final targetWidth = run.cells * metrics.cellWidth;
      final x = column * metrics.cellWidth;

      if (run.style.backgroundColor != null) {
        canvas.drawRect(
          Rect.fromLTWH(x, 0, targetWidth, metrics.cellHeight),
          Paint()..color = run.style.backgroundColor!,
        );
      }

      // 只有内容不是纯空格时才排版；整段空白不必建 TextPainter。
      if (run.text.trim().isNotEmpty) {
        final textPainter = TextPainter(
          text: TextSpan(text: run.text, style: run.style),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        final dy = (metrics.cellHeight - textPainter.height) / 2;
        textPainter.paint(canvas, Offset(x, dy));
        textPainter.dispose();
      }
      column += run.cells;
    }
    return column * metrics.cellWidth;
  }

  /// 一行的内容指纹。
  ///
  /// 用 FNV-1a 逐格累加：文字、前景/背景、宽度、几个关键标志。不追求
  /// 密码学强度，只要「不同内容极难撞到同一个值」即可。
  static int _hashOf(api.IBufferLine line, api.IBufferCell nullCell) {
    var hash = 2166136261;
    void mix(int value) {
      hash ^= value & 0xFFFFFFFF;
      hash = (hash * 16777619) & 0xFFFFFFFF;
    }

    for (var x = 0; x < line.length; x++) {
      final cell = line.getCell(x, nullCell);
      if (cell == null) break;
      final chars = cell.getChars();
      // 每个字符的低 16 位足够区分（终端里的可打印字符都在 BMP 内，
      // 宽字符的代理对也会走两次 mix）。
      for (var i = 0; i < chars.length; i++) {
        mix(chars.codeUnitAt(i));
      }
      mix(cell.getWidth());
      mix(cell.getFgColor());
      mix(cell.getBgColor());
      mix(cell.getFgColorMode());
      mix(cell.getBgColorMode());
      mix(cell.isBold());
      mix(cell.isInverse());
      mix(cell.isUnderline());
      mix(cell.isDim());
      mix(cell.isInvisible());
      mix(cell.isItalic());
      mix(cell.isStrikethrough());
    }
    return hash;
  }

  void dispose() => clear();
}

/// 生成一条纯色的 1×1 图片，用于调试标记（暂未使用，留给性能面板）。
Uint8List debugPixel() => Uint8List.fromList([0, 0, 0, 0]);
