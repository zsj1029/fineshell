/// 进程详情：点进程表的一行后，在表下方显示它的命令行、工作目录、可执行文件与环境变量。
///
/// 数据来自 agent 的 `process.detail`（读 `/proc/<pid>/`）。读不到环境变量时
/// 说明原因，不报错。
library;

import 'package:fs_client/fs_client.dart';
import 'package:material_ui/material_ui.dart';

import '../ui/codicons.dart';
import '../ui/ide_button.dart';
import '../ui/theme_colors.dart';

class ProcessDetailPanel extends StatelessWidget {
  const ProcessDetailPanel({
    required this.pid,
    required this.detail,
    required this.error,
    required this.loading,
    required this.onClose,
    super.key,
  });

  final int pid;
  final ProcessDetail? detail;
  final String? error;
  final bool loading;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: themeColors['sideBar.background'],
      child: Column(
        children: [
          Container(
            height: 26,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            color: themeColors['editorGroupHeader.tabsBackground'],
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '进程 $pid',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: themeColors['foreground'],
                    ),
                  ),
                ),
                IdeButton(
                  label: '',
                  icon: Codicons.close,
                  padding: const EdgeInsets.all(2),
                  onPressed: onClose,
                ),
              ],
            ),
          ),
          Expanded(child: _body()),
        ],
      ),
    );
  }

  Widget _body() {
    if (error != null) return _line(error!, error: true);
    final d = detail;
    if (loading || d == null) return _line('读取中…');
    return ListView(
      padding: const EdgeInsets.all(8),
      children: [
        _field('命令行', d.cmdline),
        _field('工作目录', d.cwd),
        _field('可执行文件', d.exe),
        const SizedBox(height: 6),
        Text(
          '环境变量',
          style: TextStyle(
            fontSize: 11,
            color: themeColors['descriptionForeground'],
          ),
        ),
        const SizedBox(height: 2),
        if (d.environUnavailable)
          _line('没有权限读取（需要是该进程的所有者或 root）')
        else if ((d.environ ?? const []).isEmpty)
          _line('没有环境变量')
        else
          for (final entry in d.environ!)
            Text(
              entry,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'CascadiaMono',
                color: themeColors['foreground'],
              ),
            ),
      ],
    );
  }

  Widget _field(String label, String? value) => Padding(
    padding: const EdgeInsets.only(bottom: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 72,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11,
              color: themeColors['descriptionForeground'],
            ),
          ),
        ),
        Expanded(
          child: SelectableText(
            value ?? '读取不到',
            style: TextStyle(
              fontSize: 11,
              fontFamily: 'CascadiaMono',
              color: value == null
                  ? themeColors['descriptionForeground']
                  : themeColors['foreground'],
            ),
          ),
        ),
      ],
    ),
  );

  Widget _line(String text, {bool error = false}) => Center(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12,
          color: error
              ? themeColors['errorForeground']
              : themeColors['descriptionForeground'],
        ),
      ),
    ),
  );
}
