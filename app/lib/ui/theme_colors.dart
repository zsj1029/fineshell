/// 界面颜色：VS Code 颜色键 → 颜色，供移植过来的 BaoCode 组件读取。
///
/// 只保留最小能力：读取一张颜色表（现在是 Bao Dark 的初始色），
/// 不做主题切换、不做 monaco 的主题服务。与 BaoCode 的差异见
/// docs/baocode-comparison.md。
///
/// 深色表里缺了一些界面用到的键（比如选中行的颜色只在浅色表里有），
/// 少了它们会让选中的行整行透明、看起来像"消失了"。见 [_fallbacks]。
library;

import 'package:flutter/widgets.dart';

import 'theme_initial_colors.dart';

/// 颜色表里没有的键退回哪个键，以及可选的透明度。
///
/// 真机上踩过：`list.activeSelection*` 只在浅色表里，深色表取不到 →
/// 选中行文字和底色都透明，整行看起来消失了。
const _fallbacks = <String, (String, double)>{
  'list.activeSelectionBackground': ('focusBorder', 0.28),
  'list.activeSelectionForeground': ('foreground', 1),
  'list.activeSelectionIconForeground': ('foreground', 1),
  'editorHoverWidget.background': ('editorWidget.background', 1),
  'editorHoverWidget.border': ('widget.border', 1),
  'editorHoverWidget.foreground': ('foreground', 1),
  'toolbar.hoverBackground': ('focusBorder', 0.18),
  'toolbar.activeBackground': ('focusBorder', 0.3),
  'toolbar.hoverOutline': ('focusBorder', 1),
  'button.secondaryBorder': ('button.border', 1),
  'button.separator': ('button.border', 1),
  // 菜单悬停 / 禁用色：深色表里也没有。
  'list.hoverBackground': ('focusBorder', 0.22),
  'list.hoverForeground': ('foreground', 1),
  'disabledForeground': ('descriptionForeground', 1),
};

class ThemeColors {
  const ThemeColors(this._palette);

  final Map<String, String> _palette;

  /// 颜色键对应的颜色；表里没有、也没有回退时为 null。
  Color? get(String id) {
    final hex = _palette[id];
    if (hex != null) return _parseHex(hex);
    final fallback = _fallbacks[id];
    if (fallback == null) return null;
    final base = get(fallback.$1);
    if (base == null) return null;
    final alpha = fallback.$2;
    return alpha >= 1 ? base : base.withValues(alpha: alpha);
  }

  /// 颜色键对应的颜色；缺失时为全透明（不让缺失的键画出意外的色块）。
  Color operator [](String id) => get(id) ?? const Color(0x00000000);
}

/// 当前使用的颜色表。
final ThemeColors themeColors = ThemeColors(colorThemeDarkInitialColors);

/// `#RRGGBB` 或 `#RRGGBBAA`。
Color _parseHex(String hex) {
  final digits = hex.substring(1);
  if (digits.length == 6) {
    return Color(0xFF000000 | int.parse(digits, radix: 16));
  }
  if (digits.length == 8) {
    final rgba = int.parse(digits, radix: 16);
    final argb = ((rgba & 0xFF) << 24) | (rgba >> 8);
    return Color(argb);
  }
  throw FormatException('不支持的颜色：$hex');
}
