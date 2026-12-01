/// shell 历史命令：读 `~/.bash_history` 等文件，**不调用 `history` 内建**。
///
/// ## 为什么不用 `history`
///
/// `history` 是 shell 内建，只在**交互式** shell 里存在。我们的 `exec` 走
/// `sh -c`，那里根本没有这个命令。就算硬起一个交互 shell（`bash -i`），
/// 拿到的也只是 `HISTFILE` 里的内容，受 `HISTSIZE` / `HISTFILESIZE` 截断，
/// 更早的命令永远看不到。直接读文件则不受这些限制。
///
/// ## 只给命令，不给时间
///
/// 时间戳只有远端配了 `HISTTIMEFORMAT` 才写进文件，而且那是**写入时**的
/// 行为——事后打开补不回已写的记录。大部分机器没有，给不出时间反而更一致。
/// 如果文件里恰好有 `#<epoch>` 行（别的机器配过），跳过它，别当成命令显示。
library;

import 'dart:io';

import 'package:fs_protocol/fs_protocol.dart';

/// 解析结果：命令列表 + 读的是哪个 shell 的历史文件。
class HistoryResult {
  const HistoryResult({
    required this.shell,
    required this.path,
    required this.commands,
  });

  final String shell;
  final String path;

  /// 按时间正序（旧的在前）。
  final List<String> commands;

  Map<String, Object?> toJson() => {
    'shell': shell,
    'path': path,
    'commands': commands,
  };
}

/// 候选历史文件，按顺序找第一个存在的。
///
/// `$SHELL` 优先：用户明明用 zsh，读到 bash 的历史只会让人困惑。
List<({String shell, String relative})> historyCandidates(String? shell) {
  final basename = shell == null
      ? ''
      : shell.substring(shell.lastIndexOf('/') + 1);
  return switch (basename) {
    'zsh' => const [
      (shell: 'zsh', relative: '.zsh_history'),
      (shell: 'bash', relative: '.bash_history'),
    ],
    'fish' => const [
      (shell: 'fish', relative: '.local/share/fish/fish_history'),
      (shell: 'bash', relative: '.bash_history'),
    ],
    _ => const [
      (shell: 'bash', relative: '.bash_history'),
      (shell: 'zsh', relative: '.zsh_history'),
    ],
  };
}

/// `#<epoch秒>`：至少 9 位数字。有的机器配了 `HISTTIMEFORMAT`，文件里会
/// 夹着这种行；它们不是命令，跳过。真实的命令 `# 123`（有空格）、`#!`
/// （shebang）都不匹配。
final _timestampLine = RegExp(r'^#\d{9,}$');

/// bash / 通用格式：一行一条命令，跳过时间戳行。
///
/// 已知限制：bash 的多行命令（`for`、带换行的管道）会原样写成多行，
/// 而文件里没有边界信息时无法还原——这里按行拆开。这是 `HISTFILE` 格式
/// 本身的问题（`bash` 自己回放也一样），不是解析丢了。
List<String> parseBashHistory(String text) => _splitLines(text);

/// zsh 历史。
///
/// 开了 `EXTENDED_HISTORY` 时是 `: <epoch>:<duration>;<command>`；没开时
/// 是普通的一行一条。两种都只取 `;` 后面的命令部分。
List<String> parseZshHistory(String text) {
  final extended = RegExp(r'^: \d+:\d+;(.*)$');
  final commands = <String>[];
  for (final raw in text.split('\n')) {
    final match = extended.firstMatch(raw);
    if (match != null) {
      // 多行命令里的换行存成 `\n` 转义。
      final command = match.group(1)!.replaceAll(r'\n', '\n');
      if (command.trim().isNotEmpty) commands.add(command);
      continue;
    }
    // 普通格式（或扩展格式的续行）：行尾 `\` 表示还没完。
    if (raw.trim().isEmpty) continue;
    commands.add(raw);
  }
  return _mergeBackslashJoins(commands);
}

/// fish 历史（`~/.local/share/fish/fish_history`）。
///
/// 每次记录是多行：`- cmd: <命令>`，多行命令的续行以两个空格缩进。
List<String> parseFishHistory(String text) {
  final commands = <String>[];
  StringBuffer? current;
  for (final line in text.split('\n')) {
    if (line.startsWith('- cmd: ')) {
      if (current != null) {
        final command = current.toString();
        if (command.trim().isNotEmpty) commands.add(command);
      }
      current = StringBuffer(line.substring('- cmd: '.length));
    } else if (line.startsWith('  when: ')) {
      // 时间信息：不需要，跳过。
    } else if (line.startsWith('  ') && current != null) {
      current.write('\n${line.substring(2)}');
    }
  }
  if (current != null) {
    final command = current.toString();
    if (command.trim().isNotEmpty) commands.add(command);
  }
  return commands;
}

List<String> _splitLines(String text) {
  final commands = <String>[];
  for (final line in text.split('\n')) {
    if (line.trim().isEmpty || _timestampLine.hasMatch(line)) continue;
    commands.add(line);
  }
  return _mergeBackslashJoins(commands);
}

/// 把「以 `\` 结尾」的行和下一行接上（显式续行）。没有续行时原样返回。
List<String> _mergeBackslashJoins(List<String> lines) {
  if (!lines.any((line) => line.endsWith(r'\'))) return lines;
  final merged = <String>[];
  final buffer = StringBuffer();
  for (final line in lines) {
    if (line.endsWith(r'\')) {
      buffer.write(line.substring(0, line.length - 1));
    } else {
      buffer.write(line);
      merged.add(buffer.toString());
      buffer.clear();
    }
  }
  if (buffer.isNotEmpty) merged.add(buffer.toString());
  return merged;
}

/// 按 shell 分派到对应解析器。
List<String> parseHistory(String shell, String text) => switch (shell) {
  'zsh' => parseZshHistory(text),
  'fish' => parseFishHistory(text),
  _ => parseBashHistory(text),
};

/// 读历史。
class HistoryService {
  HistoryService({
    String? home,
    String? shell,
    this.maxCommands = 2000,
  }) : _home = home,
       _shell = shell;

  final String? _home;
  final String? _shell;

  /// 最多返回多少条（从最新的往回取）：整文件可能几十万行。
  final int maxCommands;

  Future<Object?> list(Object? params, RpcCall call) async {
    if (Platform.isWindows) {
      return {'unsupported': 'Windows 上没有 shell 历史文件'};
    }
    final home =
        _home ?? Platform.environment['HOME'] ?? Directory.current.path;
    final shell = _shell ?? Platform.environment['SHELL'];

    for (final candidate in historyCandidates(shell)) {
      final file = File('$home/${candidate.relative}');
      if (!file.existsSync()) continue;
      final String text;
      try {
        text = file.readAsStringSync();
      } on FileSystemException {
        continue;
      }
      var commands = parseHistory(candidate.shell, text);
      // 取最新的 maxCommands 条，仍按时间正序返回。
      if (commands.length > maxCommands) {
        commands = commands.sublist(commands.length - maxCommands);
      }
      return HistoryResult(
        shell: candidate.shell,
        path: file.path,
        commands: commands,
      ).toJson();
    }
    return {
      'shell': null,
      'path': null,
      'commands': const <String>[],
      'unsupported': '找不到 shell 历史文件（${shell ?? '未知 shell'}）',
    };
  }

  Map<String, RpcHandler> handlers() => {Methods.historyList: list};
}
