/// 右键菜单：照 BaoCode `lib/ide/ide_menu.dart`（VS Code 自定义菜单）的尺寸与
/// 配色，只保留本应用用到的部分：图标、勾选、禁用、分隔线、贴边翻转。
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'codicons.dart';
import 'theme_colors.dart';

sealed class IdeMenuEntry {
  const IdeMenuEntry();
}

/// 一组动作之间的横线。
class IdeMenuSeparator extends IdeMenuEntry {
  const IdeMenuSeparator();
}

/// 一条动作。
class IdeMenuAction extends IdeMenuEntry {
  const IdeMenuAction(
    this.label, {
    this.onSelected,
    this.icon,
    this.enabled = true,
    this.checked = false,
    this.keybinding,
  });

  final String label;
  final VoidCallback? onSelected;

  /// 左侧 16px 图标（codicon）。
  final IconData? icon;
  final bool enabled;

  /// 显示勾选（当前选中的选项）。
  final bool checked;

  /// 右侧的快捷键提示（`Ctrl+Shift+C`）。
  final String? keybinding;
}

/// 在 [position]（全局坐标）弹出菜单。
Future<void> showIdeMenu(
  BuildContext context, {
  required Offset position,
  required List<IdeMenuEntry> entries,
}) async {
  if (entries.isEmpty) return;
  final navigator = Navigator.of(context);
  final chosen = await navigator.push<IdeMenuAction>(
    _IdeMenuRoute(position: position, entries: entries, barrierLabel: '关闭菜单'),
  );
  if (chosen == null) return;
  // 菜单退场之后再执行，动作弹窗时才不会顶着菜单。
  await WidgetsBinding.instance.endOfFrame;
  chosen.onSelected?.call();
}

class _IdeMenuRoute extends PopupRoute<IdeMenuAction> {
  _IdeMenuRoute({
    required this.position,
    required this.entries,
    required this.barrierLabel,
  });

  final Offset position;
  final List<IdeMenuEntry> entries;

  @override
  final String barrierLabel;

  /// 透明但不为 null：否则点外面关不掉。
  @override
  Color? get barrierColor => const Color(0x00000000);

  @override
  bool get barrierDismissible => true;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 100);

  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return CustomSingleChildLayout(
      delegate: _MenuLayout(position),
      child: FadeTransition(
        opacity: animation,
        child: _MenuPanel(
          entries: entries,
          onChosen: (action) => Navigator.of(context).pop(action),
        ),
      ),
    );
  }
}

/// 贴边时翻到另一侧，并留 8px 边距。
class _MenuLayout extends SingleChildLayoutDelegate {
  _MenuLayout(this.position);

  final Offset position;

  static const _margin = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.loose(
        Size(
          constraints.maxWidth - _margin * 2,
          constraints.maxHeight - _margin * 2,
        ),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    var x = position.dx;
    var y = position.dy;
    if (x + childSize.width > size.width - _margin) {
      x = size.width - _margin - childSize.width;
    }
    if (y + childSize.height > size.height - _margin) {
      y = size.height - _margin - childSize.height;
    }
    return Offset(
      x.clamp(_margin, size.width - _margin),
      y.clamp(_margin, size.height - _margin),
    );
  }

  @override
  bool shouldRelayout(_MenuLayout oldDelegate) =>
      oldDelegate.position != position;
}

class _MenuPanel extends StatefulWidget {
  const _MenuPanel({required this.entries, required this.onChosen});

  final List<IdeMenuEntry> entries;
  final void Function(IdeMenuAction action) onChosen;

  @override
  State<_MenuPanel> createState() => _MenuPanelState();
}

class _MenuPanelState extends State<_MenuPanel> {
  int? _hovered;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 160),
      decoration: BoxDecoration(
        color: themeColors['menu.background'],
        border: Border.all(color: themeColors['menu.border']),
        borderRadius: BorderRadius.circular(8),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(7),
        child: DefaultTextStyle(
          style: TextStyle(
            fontSize: 13,
            color: themeColors['menu.foreground'],
            fontWeight: FontWeight.w400,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: IntrinsicWidth(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var index = 0; index < widget.entries.length; index++)
                    switch (widget.entries[index]) {
                      IdeMenuSeparator() => Container(
                        height: 1,
                        margin: const EdgeInsets.symmetric(vertical: 5),
                        color: themeColors['menu.separatorBackground'],
                      ),
                      final IdeMenuAction action => _item(action, index),
                    },
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _item(IdeMenuAction action, int index) {
    final enabled = action.enabled;
    final selected = enabled && _hovered == index;
    final color = !enabled
        ? themeColors['disabledForeground']
        : (selected
              ? themeColors['foreground']
              : themeColors['menu.foreground']);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = index),
      onExit: (_) {
        if (_hovered == index) setState(() => _hovered = null);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? () => widget.onChosen(action) : null,
        child: Container(
          height: 24,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: selected ? themeColors['list.hoverBackground'] : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              // 勾选列（没有勾选时留空，让图标和文字对齐）。
              SizedBox(
                width: 22,
                child: action.checked
                    ? Icon(Codicons.check, size: 14, color: color)
                    : null,
              ),
              if (action.icon != null) ...[
                Icon(action.icon, size: 16, color: color),
                const SizedBox(width: 6),
              ],
              Text(action.label, style: TextStyle(fontSize: 13, color: color)),
              const SizedBox(width: 20),
              if (action.keybinding != null)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Text(
                    action.keybinding!,
                    style: TextStyle(
                      fontSize: 11,
                      color: color.withValues(alpha: enabled ? 0.7 : 0.4),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
