/// 紧凑输入控件：照 BaoCode 的 InputBox（VS Code 的 `input.*` 颜色、4px 圆角、
/// 13px 文字），替代 Material 默认那套又大又空的表单控件。
library;

import 'package:material_ui/material_ui.dart';

import 'codicons.dart';
import 'theme_colors.dart';

/// 一行小标签（11px、次要色）。
class CompactLabel extends StatelessWidget {
  const CompactLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(fontSize: 11, color: themeColors['descriptionForeground']),
  );
}

/// 紧凑文本框。
class CompactField extends StatelessWidget {
  const CompactField({
    required this.controller,
    this.hint = '',
    this.obscure = false,
    this.autofocus = false,
    this.enabled = true,
    this.onChanged,
    this.onSubmitted,
    this.suffix,
    this.height = 26,
    super.key,
  });

  final TextEditingController controller;
  final String hint;
  final bool obscure;
  final bool autofocus;
  final bool enabled;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  /// 右侧附加（例如「显示」按钮）。
  final Widget? suffix;
  final double height;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: height,
      child: TextField(
        controller: controller,
        obscureText: obscure,
        autofocus: autofocus,
        enabled: enabled,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
        style: TextStyle(
          fontSize: 12.5,
          color: themeColors['input.foreground'],
        ),
        decoration: InputDecoration(
          isDense: true,
          hintText: hint,
          hintStyle: TextStyle(
            fontSize: 12,
            color: themeColors['input.placeholderForeground'],
          ),
          suffixIcon: suffix,
          suffixIconConstraints: const BoxConstraints(
            minWidth: 24,
            minHeight: 24,
          ),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 7,
            vertical: 5,
          ),
          filled: true,
          fillColor: themeColors['input.background'],
          border: _border(themeColors['input.border']),
          enabledBorder: _border(themeColors['input.border']),
          disabledBorder: _border(themeColors['widget.border']),
          focusedBorder: _border(themeColors['focusBorder']),
        ),
      ),
    );
  }

  static OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(4),
    borderSide: BorderSide(color: color),
  );
}

/// VS Code 风格的小勾选框（默认的 Checkbox 有 48px 的点击区，太大）。
class CompactCheckbox extends StatelessWidget {
  const CompactCheckbox({
    required this.value,
    required this.onChanged,
    required this.label,
    this.enabled = true,
    super.key,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String label;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final active = enabled;
    return InkWell(
      onTap: active ? () => onChanged(!value) : null,
      borderRadius: BorderRadius.circular(3),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: value ? themeColors['focusBorder'] : Colors.transparent,
                border: Border.all(
                  color: value
                      ? themeColors['focusBorder']
                      : themeColors['input.border'],
                ),
                borderRadius: BorderRadius.circular(3),
              ),
              child: value
                  ? const Icon(Codicons.check, size: 11, color: Colors.white)
                  : null,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                color: active
                    ? themeColors['foreground']
                    : themeColors['descriptionForeground'],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
