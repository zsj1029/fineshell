/// 浏览器里的渲染演示：不连主机，把一段真实的终端输出喂给渲染器。
///
/// 目的是在**没有 C++ 工具链**的机器上也能看到渲染效果：颜色、粗体、
/// 真彩色、宽字符、光标。真机连接（ssh + agent）只在桌面上可用。
library;

import 'dart:convert';

import 'package:bao_xterm/headless/public/terminal.dart';
import 'package:material_ui/material_ui.dart';

import 'terminal/terminal_screen.dart';

/// ANSI 转义序列里那些不好直接写在字符串里的字符。
///
/// 用 raw string：`r'\x1b'` 是反斜杠加 x1b 三个字面字符，再经 `String.fromCharCodes`
/// 变成真 ESC。普通字符串里的 `\x1b` 会被 Dart 直接解析成 ESC，而提示符里的
/// `$` 又会被当成插值起点——两者混在一起就很难写对。
const _esc = '\x1b';
const _crlf = '\r\n';

/// shell 提示符 `$ `：`\$` 是 Dart 字符串里转义后的字面美元符。
const _prompt = '$_esc[1;32m\$ $_esc[0m';

/// 演示脚本：每段是一次「程序输出」，颜色、属性、宽字符都覆盖到。
final List<String> _script = [
  // ls --color
  '$_prompt$_esc[1mls$_esc[0m --color=always$_crlf'
      '$_esc[1;34mdir/$_esc[0m  $_esc[32mrun.sh$_esc[0m  README.md  '
      '$_esc[1;31mbuild.log$_esc[0m$_crlf',
  // 类似 htop：反显的标题行 + 彩色进程列表
  '$_prompt$_esc[1mhtop$_esc[0m$_crlf'
      '$_esc[7m  CPU[|||||||       35%]   Mem[||||||||||   52%]  $_esc[0m$_crlf'
      '$_esc[33m  1200 root     0.7%  1.2%  /usr/bin/containerd$_esc[0m$_crlf'
      '$_esc[36m  2044 zsj10    2.1%  4.8%  node server.js$_esc[0m$_crlf',
  // 宽字符与装饰
  '$_prompt$_esc[1mecho 中文与 emoji$_esc[0m$_crlf'
      '中文与 emoji 😀 🚀 ✨$_crlf'
      '$_esc[4m下划线$_esc[0m $_esc[9m删除线$_esc[0m $_esc[3m斜体$_esc[0m$_crlf',
  // 256 色与真彩色
  '256 色：$_esc[38;5;196m█$_esc[38;5;208m█$_esc[38;5;226m█'
      '$_esc[38;5;46m█$_esc[38;5;51m█$_esc[38;5;27m█$_esc[38;5;129m█$_esc[0m$_crlf'
      '真彩色：$_esc[38;2;255;99;71m█$_esc[38;2;120;200;255m█'
      '$_esc[38;2;160;120;255m█$_esc[0m$_crlf',
  // 说明
  '$_prompt$_esc[1;33m提示$_esc[0m $_esc[90m这是最小可用的渲染器$_esc[0m$_crlf'
      '点上方按钮继续，或直接在终端里打字。$_crlf',
];

void main() => runApp(const DemoApp());

class DemoApp extends StatelessWidget {
  const DemoApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'FinalShell 渲染演示',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
    home: const DemoPage(),
  );
}

class DemoPage extends StatefulWidget {
  const DemoPage({super.key});

  @override
  State<DemoPage> createState() => _DemoPageState();
}

class _DemoPageState extends State<DemoPage> {
  final Terminal _terminal = Terminal();
  final FocusNode _focus = FocusNode();
  int _step = 0;

  @override
  void initState() {
    super.initState();
    _next();
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _next() {
    if (_step >= _script.length) return;
    _terminal.write(utf8.encode(_script[_step]));
    _step++;
  }

  void _restart() {
    _terminal.write(utf8.encode('$_esc[2J$_esc[H'));
    _step = 0;
    _next();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('终端渲染演示'),
        actions: [
          TextButton.icon(
            onPressed: _next,
            icon: const Icon(Icons.play_arrow, size: 18),
            label: const Text('下一段'),
          ),
          TextButton(onPressed: _restart, child: const Text('重来')),
          const SizedBox(width: 12),
        ],
      ),
      body: TerminalScreen(
        terminal: _terminal,
        focusNode: _focus,
        onData: (data) => _terminal.write(utf8.encode(data)),
        onResize: (columns, rows) => _terminal.resize(columns, rows),
      ),
    );
  }
}
