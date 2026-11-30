/// 「命令」模式：快捷命令的列表、运行、删除，以及添加表单。
library;

import 'package:material_ui/material_ui.dart';

import '../ui/codicons.dart';
import '../ui/ide_button.dart';
import '../ui/theme_colors.dart';
import 'quick_command.dart';

class CommandPanel extends StatefulWidget {
  const CommandPanel({required this.commands, required this.onRun, super.key});

  final QuickCommandList commands;

  /// 运行一条命令：由终端区把它送到当前终端（同步输入开启时会扇出）。
  final void Function(String command) onRun;

  @override
  State<CommandPanel> createState() => _CommandPanelState();
}

class _CommandPanelState extends State<CommandPanel> {
  final _name = TextEditingController();
  final _command = TextEditingController();
  String? _formError;

  @override
  void dispose() {
    _name.dispose();
    _command.dispose();
    super.dispose();
  }

  void _add() {
    final added = widget.commands.add(name: _name.text, command: _command.text);
    setState(() => _formError = added ? null : '名称和命令都不能为空');
    if (added) {
      _name.clear();
      _command.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: themeColors['editor.background'],
      child: Column(
        children: [
          Expanded(
            child: ListenableBuilder(
              listenable: widget.commands,
              builder: (context, _) {
                final entries = widget.commands.commands;
                if (entries.isEmpty) {
                  return Center(
                    child: Text(
                      '还没有快捷命令，在下面添加一条',
                      style: TextStyle(
                        fontSize: 12,
                        color: themeColors['descriptionForeground'],
                      ),
                    ),
                  );
                }
                return ListView(
                  children: [
                    for (final entry in entries)
                      _CommandRow(
                        entry: entry,
                        onRun: () => widget.onRun(entry.command),
                        onDelete: () => widget.commands.remove(entry.id),
                      ),
                  ],
                );
              },
            ),
          ),
          Container(height: 1, color: themeColors['panel.border']),
          Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                SizedBox(width: 120, child: _field(_name, '名称')),
                const SizedBox(width: 6),
                Expanded(child: _field(_command, '命令，如 df -h', mono: true)),
                const SizedBox(width: 6),
                IdeButton(label: '添加', icon: Codicons.add, onPressed: _add),
              ],
            ),
          ),
          if (_formError != null)
            Padding(
              padding: const EdgeInsets.only(left: 8, bottom: 6),
              child: Text(
                _formError!,
                style: TextStyle(
                  fontSize: 11,
                  color: themeColors['errorForeground'],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _field(
    TextEditingController controller,
    String hint, {
    bool mono = false,
  }) {
    return TextField(
      controller: controller,
      onSubmitted: (_) => _add(),
      style: TextStyle(
        fontSize: 12,
        fontFamily: mono ? 'CascadiaMono' : null,
        color: themeColors['input.foreground'],
      ),
      decoration: InputDecoration(
        isDense: true,
        hintText: hint,
        hintStyle: TextStyle(
          fontSize: 12,
          color: themeColors['input.placeholderForeground'],
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        filled: true,
        fillColor: themeColors['input.background'],
        border: _border(themeColors['input.border']),
        enabledBorder: _border(themeColors['input.border']),
        focusedBorder: _border(themeColors['focusBorder']),
      ),
    );
  }

  static OutlineInputBorder _border(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(4),
    borderSide: BorderSide(color: color),
  );
}

class _CommandRow extends StatelessWidget {
  const _CommandRow({
    required this.entry,
    required this.onRun,
    required this.onDelete,
  });

  final QuickCommand entry;
  final VoidCallback onRun;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: themeColors['panel.border'])),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.name,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: themeColors['foreground'],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  entry.command,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'CascadiaMono',
                    color: themeColors['descriptionForeground'],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          IdeButton(label: '运行', icon: Codicons.play, onPressed: onRun),
          const SizedBox(width: 6),
          IdeButton(
            label: '',
            icon: Codicons.trash,
            secondary: true,
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}
