/// 终端选区：按缓冲区绝对行与列记录。
///
/// 单独成文件是为了避免循环依赖：渲染层（terminal_screen）与交互层
/// （terminal_controller）都要用这个类型。
library;

/// 选区：缓冲区行 + 列。
class TerminalSelection {
  const TerminalSelection({
    required this.startRow,
    required this.startColumn,
    required this.endRow,
    required this.endColumn,
  });

  final int startRow;
  final int startColumn;
  final int endRow;
  final int endColumn;

  TerminalSelection copyWith({
    int? startRow,
    int? startColumn,
    int? endRow,
    int? endColumn,
  }) => TerminalSelection(
    startRow: startRow ?? this.startRow,
    startColumn: startColumn ?? this.startColumn,
    endRow: endRow ?? this.endRow,
    endColumn: endColumn ?? this.endColumn,
  );
}

