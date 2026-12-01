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
    this.loadHistory,
    super.key,
  });

  /// 发出一行：末尾已带 `\r`，原样写给终端。
  final void Function(String line) onSubmit;

  /// Esc 时把焦点还给终端。
  final FocusNode? terminalFocus;

  /// 历史最多保留几条（本次连接内有效，不落盘）。
  final int maxHistory;

  /// 从**远端主机**取历史（`~/.bash_history` 等）。null 表示没有远端可问。
  ///
  /// 不能只靠本机记的：用户多半是在终端里直接敲命令的，那些不会经过
  /// 这个输入栏。只凭输入栏自己的记录，历史按钮经常是空的。
  final Future<List<String>> Function()? loadHistory;

  @override
  State<CommandBar> createState() => _CommandBarState();
}

class _CommandBarState extends State<CommandBar> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();

  /// 旧到新。
  final List<String> _history = [];

  /// 远端历史（已去重合并），最新在后。取过一次就缓存。
  List<String>? _remoteHistory;
  bool _loadingRemote = false;

  /// 正在用 ↑↓ 翻看的位置；null 表示在编辑新行。
  int? _browsing;

  /// 进入翻看前正在输入的内容，按 ↓ 回到最新时恢复。
  String _draft = '';

  /// 界面用的历史 = 远端历史 + 本栏输入过的（去重，本栏的更新）。
  List<String> get _allHistory {
    final remote = _remoteHistory ?? const <String>[];
    final local = _history;
    if (local.isEmpty) return remote;
    // 本栏的记录覆盖远端里重复的（保持远端顺序，再补本栏独有的）。
    final localSet = local.toSet();
    return [
      for (final cmd in remote)
        if (!localSet.contains(cmd)) cmd,
      ...local,
    ];
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// 拉远端历史；失败或没有远端时静默忽略（本栏的记录仍然可用）。
  Future<void> _ensureRemoteHistory() async {
    final loader = widget.loadHistory;
    if (loader == null || _remoteHistory != null || _loadingRemote) return;
    _loadingRemote = true;
    try {
      final commands = await loader();
      if (!mounted) return;
      setState(() => _remoteHistory = commands);
    } on Object {
      // 远端读不到（没有历史文件、断线）：不影响本栏输入。
    } finally {
      _loadingRemote = false;
    }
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
    final value = _allHistory[index];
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
      // 第一次按 ↑ 时顺手把远端历史拉回来（异步，不阻塞按键）。
      unawaited(_ensureRemoteHistory());
      final history = _allHistory;
      if (history.isEmpty) return KeyEventResult.handled;
      if (_browsing == null) {
        _draft = _text.text;
        _browsing = history.length - 1;
      } else if (_browsing! > 0) {
        _browsing = _browsing! - 1;
      }
      _showAt(_browsing!);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      final index = _browsing;
      if (index == null) return KeyEventResult.ignored;
      final history = _allHistory;
      if (index < history.length - 1) {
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
    // 打开菜单前先拉远端历史：用户点「历史」就是要看主机上的记录。
    await _ensureRemoteHistory();
    if (!mounted) return;
    final history = _allHistory;
    if (history.isEmpty) return;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    // 最新的在上面；最多列 50 条，免得菜单太长。
    final recent = history.reversed.take(50).toList();
    // 自己的面板，不用 showMenu：Material 的菜单行高 48、水平内边距按内容
    // 收缩，长命令会被截断且一屏看不到几条。这里要的是「紧凑 + 够宽」。
    final picked = await showDialog<String>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (context) => _HistoryPanel(
        commands: recent,
        anchor: anchor,
        overlay: overlay,
      ),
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

/// 历史命令面板。
///
/// 自己画而不是用 `showMenu`：要**紧凑**（每行 22px，一屏能多看几条）且
/// **够宽**（长命令横向可滚动，不截断成一截）。Material 的菜单行高 48，
/// 按内容宽度收缩，这两点都做不到。
class _HistoryPanel extends StatefulWidget {
  const _HistoryPanel({
    required this.commands,
    required this.anchor,
    required this.overlay,
  });

  final List<String> commands;

  /// 「历史」按钮在**全局**坐标里的矩形：面板从它上方弹出。
  final Rect anchor;

  /// 覆盖层的尺寸，用来算出面板最大宽度。
  final RenderBox overlay;

  @override
  State<_HistoryPanel> createState() => _HistoryPanelState();
}

class _HistoryPanelState extends State<_HistoryPanel> {
  int? _hovered;

  /// 面板宽度：尽量宽，长命令看得全。只留 8px 边距，屏幕够宽就用满。
  static const _margin = 8.0;

  @override
  Widget build(BuildContext context) {
    final screen = widget.overlay.size;
    // 用满可用宽度（只扣两边边距），最小 360 免得超窄窗口放不下。
    final width = (screen.width - _margin * 2).clamp(360.0, screen.width);
    final maxHeight = screen.height * 0.6;
    // 从「历史」按钮上方弹出；上方空间不够就往下放。
    var top = widget.anchor.top - maxHeight - 4;
    if (top < _margin) top = widget.anchor.bottom + 4;
    top = top.clamp(_margin, (screen.height - maxHeight - _margin).clamp(0, screen.height));
    final left = widget.anchor.left.clamp(
      _margin,
      (screen.width - width - _margin).clamp(_margin, screen.width),
    );

    // showDialog 的内容默认居中；用占满全屏的 Stack 才能按坐标摆。
    return SizedBox.expand(
      child: Stack(
        children: [
          Positioned(
            left: left,
            top: top,
            width: width,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: _panel(),
            ),
          ),
        ],
      ),
    );
  }

  Widget _panel() {
    return Container(
      decoration: BoxDecoration(
        color: themeColors['menu.background'],
        border: Border.all(color: themeColors['menu.border']),
        borderRadius: BorderRadius.circular(6),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(5),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.6,
          ),
          // 横竖双向滚动：竖向翻多条，横向拖长命令看全（不省略、不换行）。
          // 外层横向滚动 + IntrinsicWidth：列宽取最宽那行的自然宽度，所有
          // 行一起对齐、一起滚动。
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: IntrinsicWidth(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var index = 0; index < widget.commands.length; index++)
                      _row(index, widget.commands[index]),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 一行历史命令。
  Widget _row(int index, String command) {
    final hovered = _hovered == index;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = index),
      onExit: (_) {
        if (_hovered == index) setState(() => _hovered = null);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => Navigator.of(context).pop(command),
        child: Container(
          // 紧凑行高：默认菜单是 48，这里 22 一屏能多看一倍。
          height: 22,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          color: hovered ? themeColors['list.hoverBackground'] : null,
          alignment: Alignment.centerLeft,
          // 不省略、不换行：长命令横向滚动看全（外层 IntrinsicWidth 取
          // 最宽行的自然宽度）。
          child: Text(
            command,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontFamily: 'CascadiaMono',
              fontSize: 12,
              height: 1.15,
              color: themeColors['menu.foreground'],
            ),
          ),
        ),
      ),
    );
  }
}
