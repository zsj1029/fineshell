/// 渲染性能基准：全屏重绘与滚动两种典型负载。
///
/// 不是断言绝对耗时（跑测试的机器差异太大），而是**对比**：同一份内容
/// 画 N 帧，缓存版应该显著快于每次重录。这个比值稳定得多。
library;

import 'dart:async';
import 'dart:ui' show PictureRecorder;

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:fineshell/terminal/terminal_paint_cache.dart';
import 'package:fineshell/terminal/terminal_screen.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Terminal> _terminal(
  String data, {
  int rows = 40,
  int columns = 120,
}) async {
  final terminal = Terminal();
  terminal.resize(columns, rows);
  final done = Completer<void>();
  terminal.write(data, () => done.complete());
  await done.future;
  return terminal;
}

/// 一屏看起来像 htop 的内容（带颜色的多列）。
String _htopLike() {
  final buffer = StringBuffer();
  for (var row = 0; row < 40; row++) {
    for (var column = 0; column < 6; column++) {
      buffer.write('\x1b[3${column % 8}m');
      buffer.write('proc${row}_$column'.padRight(18));
    }
    buffer.write('\x1b[0m\r\n');
  }
  return buffer.toString();
}

void main() {
  late TerminalLinePainter painter;
  late TerminalMetrics metrics;

  setUpAll(() {
    metrics = TerminalMetrics.measure(fontSize: 14);
    painter = TerminalLinePainter(palette: TerminalPalette.dark, fontSize: 14);
  });

  /// 逐帧全量重画（旧做法）。
  void paintWithoutCache(
    Terminal terminal,
    Canvas canvas,
    int rows,
    int columns,
    int top,
  ) {
    final buffer = terminal.buffer.active;
    final nullCell = buffer.getNullCell();
    for (var row = 0; row < rows; row++) {
      final line = buffer.getLine(top + row);
      if (line == null) continue;
      final runs = painter.runs(line, nullCell);
      var column = 0;
      for (final run in runs) {
        if (column >= columns) break;
        if (run.text.trim().isNotEmpty) {
          final textPainter = TextPainter(
            text: TextSpan(text: run.text, style: run.style),
            textDirection: TextDirection.ltr,
            maxLines: 1,
          )..layout();
          textPainter.paint(
            canvas,
            Offset(column * metrics.cellWidth, row * metrics.cellHeight),
          );
          textPainter.dispose();
        }
        column += run.cells;
      }
    }
  }

  test('静态画面：缓存版远快于逐帧全量重画', () async {
    final terminal = await _terminal(_htopLike());
    final cache = TerminalPainterCache(
      painter: painter,
      metrics: metrics,
      palette: TerminalPalette.dark,
    );

    const frames = 60;
    const top = 0;

    // 预热（第一次要把行录进去）。
    {
      final recorder = PictureRecorder();
      final canvas = Canvas(recorder);
      cache.paint(
        canvas,
        const Size(960, 640),
        terminal: terminal,
        rows: 40,
        columns: 120,
        top: top,
      );
      recorder.endRecording().dispose();
    }

    final cachedWatch = Stopwatch()..start();
    for (var i = 0; i < frames; i++) {
      final recorder = PictureRecorder();
      final canvas = Canvas(recorder);
      cache.paint(
        canvas,
        const Size(960, 640),
        terminal: terminal,
        rows: 40,
        columns: 120,
        top: top,
      );
      recorder.endRecording().dispose();
    }
    cachedWatch.stop();

    final plainWatch = Stopwatch()..start();
    for (var i = 0; i < frames; i++) {
      final recorder = PictureRecorder();
      final canvas = Canvas(recorder);
      paintWithoutCache(terminal, canvas, 40, 120, top);
      recorder.endRecording().dispose();
    }
    plainWatch.stop();

    final ratio =
        plainWatch.elapsedMicroseconds /
        cachedWatch.elapsedMicroseconds.clamp(1, 1 << 62);
    // ignore: avoid_print
    print(
      '静态画面 $frames 帧：缓存 ${cachedWatch.elapsedMilliseconds}ms，'
      '全量 ${plainWatch.elapsedMilliseconds}ms，快 ${ratio.toStringAsFixed(1)}x',
    );

    expect(
      ratio,
      greaterThan(2),
      reason: '缓存版应该至少快 2 倍（实测 ${ratio.toStringAsFixed(1)}x）',
    );
    cache.dispose();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('滚动：行缓存让滚动不重录', () async {
    final terminal = await _terminal(
      List.generate(200, (i) => 'line $i '.padRight(100)).join('\r\n'),
    );
    final cache = TerminalPainterCache(
      painter: painter,
      metrics: metrics,
      palette: TerminalPalette.dark,
    );

    // 滚到中间，先把 200 行都过一遍建立缓存。
    for (var top = 0; top < 160; top += 40) {
      final recorder = PictureRecorder();
      cache.paint(
        Canvas(recorder),
        const Size(960, 640),
        terminal: terminal,
        rows: 40,
        columns: 120,
        top: top,
      );
      recorder.endRecording().dispose();
    }

    // 现在逐行滚动 40 次：每次只有 1 行新进入视野，其余都在缓存里。
    final watch = Stopwatch()..start();
    for (var i = 0; i < 40; i++) {
      final recorder = PictureRecorder();
      cache.paint(
        Canvas(recorder),
        const Size(960, 640),
        terminal: terminal,
        rows: 40,
        columns: 120,
        top: 40 + i,
      );
      recorder.endRecording().dispose();
    }
    watch.stop();

    // ignore: avoid_print
    print('逐行滚动 40 帧：${watch.elapsedMilliseconds}ms');
    expect(cache.cachedLines, lessThanOrEqualTo(40 * 3));
    cache.dispose();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
