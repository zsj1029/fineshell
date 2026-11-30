/// 快捷命令：常用命令的名称与内容，存在本机，点一下就发到终端。
///
/// 存储与 [HostStore] 同一套做法：原子写入、解析失败时隔离备份而不是静默丢数据。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ChangeNotifier;

class QuickCommand {
  const QuickCommand({
    required this.id,
    required this.name,
    required this.command,
  });

  final String id;

  /// 界面上显示的名字。
  final String name;

  /// 实际发给终端的内容（不含结尾的回车，运行时再加）。
  final String command;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'command': command};

  factory QuickCommand.fromJson(Map<String, Object?> json) => QuickCommand(
    id: json['id'] as String,
    name: json['name'] as String? ?? '',
    command: json['command'] as String? ?? '',
  );
}

class QuickCommandStore {
  QuickCommandStore({required this.file});

  /// 存到哪里。
  final String Function() file;

  /// 读全部；文件不存在返回空列表，解析失败隔离备份后返回空列表。
  List<QuickCommand> load() {
    final path = file();
    final text = _readFile(path);
    if (text == null) return [];
    final json = _decode(text);
    if (json == null) {
      _quarantine(path);
      return [];
    }
    final entries = (json['commands'] as List?)?.whereType<Map>() ?? const [];
    return [
      for (final entry in entries)
        QuickCommand.fromJson(entry.cast<String, Object?>()),
    ];
  }

  /// 原子替换：先写临时文件再改名。
  void save(List<QuickCommand> commands) {
    final path = file();
    final directory = _parentOf(path);
    directory.createSync(recursive: true);
    final json = const JsonEncoder.withIndent('  ').convert({
      'version': 1,
      'commands': [for (final command in commands) command.toJson()],
    });
    final temporary = File('$path.tmp');
    temporary.writeAsStringSync(json, flush: true);
    temporary.renameSync(path);
  }

  static String? _readFile(String path) {
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync() : null;
  }

  /// 空内容不是损坏文件，返回空对象。
  static Map<String, Object?>? _decode(String text) {
    if (text.trim().isEmpty) return const {};
    try {
      final json = jsonDecode(text);
      return json is Map ? json.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  static void _quarantine(String path) {
    try {
      File(path).renameSync('$path.broken');
    } on Object {
      // 连改名都失败就算了，下次保存会覆盖。
    }
  }

  static Directory _parentOf(String path) {
    final index = path.lastIndexOf(RegExp(r'[\\/]'));
    return Directory(index <= 0 ? '.' : path.substring(0, index));
  }
}

/// 快捷命令列表：增删与通知。存储与通知分开，同 [HostList]。
class QuickCommandList extends ChangeNotifier {
  QuickCommandList({required this.store}) : _commands = store.load();

  final QuickCommandStore store;
  List<QuickCommand> _commands;
  int _counter = 0;

  List<QuickCommand> get commands => List.unmodifiable(_commands);

  /// 添加一条。名称或命令去掉首尾空白后为空则不添加，返回 false。
  bool add({required String name, required String command}) {
    final trimmedName = name.trim();
    final trimmedCommand = command.trim();
    if (trimmedName.isEmpty || trimmedCommand.isEmpty) return false;
    final entry = QuickCommand(
      id: _newId(),
      name: trimmedName,
      command: trimmedCommand,
    );
    _commands = [..._commands, entry];
    _persist();
    return true;
  }

  void remove(String id) {
    _commands = [
      for (final entry in _commands)
        if (entry.id != id) entry,
    ];
    _persist();
  }

  String _newId() {
    _counter += 1;
    return 'cmd-${DateTime.now().microsecondsSinceEpoch}-$_counter';
  }

  void _persist() {
    store.save(_commands);
    notifyListeners();
  }
}
