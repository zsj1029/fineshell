// 界面用到的颜色键必须都能解析出颜色，且不能是全透明——真机上踩过：
// `list.activeSelection*` 只在浅色表里，深色表取不到，选中的行整行变透明，
// 看起来像「选中后这一行消失了」。
import 'package:fineshell/ui/theme_colors.dart';
import 'package:flutter_test/flutter_test.dart';

const _keysUsedByApp = [
  // 网络页的选中行
  'list.activeSelectionBackground',
  'list.activeSelectionForeground',
  // 标签条 / 状态栏 / 侧栏
  'tab.activeBackground',
  'tab.inactiveBackground',
  'tab.activeForeground',
  'tab.inactiveForeground',
  'tab.activeBorderTop',
  'tab.border',
  'editorGroupHeader.tabsBackground',
  'editorGroup.border',
  'editor.background',
  'statusBar.background',
  'statusBar.foreground',
  'sideBar.background',
  'sideBar.border',
  'panel.border',
  'foreground',
  'descriptionForeground',
  'errorForeground',
  'focusBorder',
  // 输入框 / 菜单
  'input.background',
  'input.border',
  'input.foreground',
  'input.placeholderForeground',
  'menu.foreground',
  // 移植过来的 Baocode 组件
  'button.background',
  'button.foreground',
  'button.border',
  'button.hoverBackground',
  'button.secondaryBackground',
  'button.secondaryForeground',
  'button.secondaryHoverBackground',
  'button.secondaryBorder',
  'editorHoverWidget.background',
  'editorHoverWidget.foreground',
  'editorHoverWidget.border',
  'toolbar.hoverBackground',
  'toolbar.activeBackground',
  'editorWidget.background',
  'widget.border',
];

void main() {
  test('界面用到的颜色键都能解析，且不是全透明', () {
    for (final key in _keysUsedByApp) {
      final color = themeColors.get(key);
      expect(color, isNotNull, reason: '$key 没有颜色（深色表缺键且无回退）');
      expect(color!.a, greaterThan(0), reason: '$key 是透明的');
    }
  });

  test('选中行文字和底色都不透明', () {
    final background = themeColors['list.activeSelectionBackground'];
    final foreground = themeColors['list.activeSelectionForeground'];
    expect(background.a, greaterThan(0));
    expect(foreground.a, greaterThan(0));
  });

  test('缺失且没有回退的键仍是透明（不画出意外色块）', () {
    expect(themeColors['完全不存在的键'].a, 0);
  });
}
