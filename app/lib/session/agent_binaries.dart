/// 应用携带的远端 agent 构建。
///
/// 打包时放在 `assets/agent/fs-agent-<platform>`；开发时也可以直接从仓库
/// 根的 `build/` 取（`dart run packages/fs_agent/tool/build_agent.dart -o
/// build/fs-agent-linux-x64`）。找不到时返回 null，连接时给出明确提示。
library;

import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:fs_client/fs_client.dart';
import 'package:path/path.dart' as p;

/// 从 Flutter 资源读 agent。
class AssetAgentBinaries implements AgentBinaries {
  const AssetAgentBinaries({this.version = agentVersion});

  /// 必须和 `packages/fs_agent/bin/agent.dart` 的 `_version` 一致：
  /// 远端路径按它分目录，版本变了才会重新上传。
  static const agentVersion = '0.3.9';

  @override
  final String version;

  @override
  Future<List<int>?> read(String platform) async {
    final name = 'fs-agent-$platform';
    try {
      final data = await rootBundle.load('assets/agent/$name');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } on Object {
      // 资源里没有：可能是开发环境还没收集二进制，往下找 build 目录。
    }
    for (final folder in const ['build', '../build', '../../build']) {
      final file = File(p.join(Directory.current.path, folder, name));
      try {
        if (await file.exists()) return await file.readAsBytes();
      } on FileSystemException {
        // 没权限或路径不存在，试下一个。
      }
    }
    return null;
  }

  /// 把本机平台的 agent 落到用户数据目录，返回可执行文件路径。
  ///
  /// 本地终端需要的是一个**文件**（`Process.start` 不能直接从资源里跑），
  /// 所以第一次用时把打包的字节写出来；版本变了就是新目录。
  /// [directory] 只给测试用。
  Future<String> ensureLocalAgent({Directory? directory}) async {
    final platform = localPlatform();
    final bytes = await read(platform);
    if (bytes == null) {
      throw StateError(
        '应用里没有 $platform 的 agent 构建；先运行 '
        'app/tool/collect_agents.dart，或设置 FS_AGENT 指向一个可执行文件。',
      );
    }
    final base = directory ?? _dataDirectory();
    final name = Platform.isWindows ? 'fs-agent.exe' : 'fs-agent';
    final file = File(p.join(base.path, 'agent', version, name));
    if (!await file.exists() || await file.length() != bytes.length) {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      if (!Platform.isWindows) {
        await Process.run('chmod', ['755', file.path]);
      }
    }
    return file.path;
  }

  /// 当前运行应用的平台名（`windows-x64`、`linux-arm64`…）。
  static String localPlatform() {
    final os = Platform.isWindows
        ? 'windows'
        : Platform.isMacOS
        ? 'darwin'
        : 'linux';
    String machine;
    if (Platform.isWindows) {
      machine = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'x64';
    } else {
      try {
        machine = Process.runSync('uname', ['-m']).stdout.toString();
      } on Object {
        machine = '';
      }
    }
    final lower = machine.toLowerCase();
    final arch = lower.contains('arm64') || lower.contains('aarch64')
        ? 'arm64'
        : 'x64';
    return '$os-$arch';
  }

  /// 和主机配置放在同一个应用数据目录下（见 `main.dart` 的 `_hostsFile`）。
  static Directory _dataDirectory() {
    final environment = Platform.environment;
    final base =
        environment['APPDATA'] ??
        environment['XDG_CONFIG_HOME'] ??
        environment['HOME'] ??
        Directory.current.path;
    return Directory(p.join(base, 'FinalShell'));
  }
}
