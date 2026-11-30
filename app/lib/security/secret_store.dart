/// 本机保管的密码：交给系统的钥匙串，不写进主机配置的 JSON。
///
/// - Windows：DPAPI（当前用户），密文放 `<数据目录>/FinalShell/secrets/`；
/// - macOS：登录钥匙串（`security`）；
/// - Linux：Secret Service（`secret-tool`）；
/// - 都没有时：**拒绝保存**并说明原因——不退化成明文文件。
///
/// 移植自 BaoCode `lib/models/secret_store*.dart` 的思路（见 VENDOR.md）；
/// 这里只保留系统钥匙串，去掉了它的明文文件回退。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'windows_dpapi.dart';

class SecretStoreException implements Exception {
  const SecretStoreException(this.message);
  final String message;
  @override
  String toString() => message;
}

abstract interface class SecretStore {
  /// 本机能不能保存密码（缺钥匙环时为 false，界面据此禁用勾选）。
  bool get available;

  /// 读 [id]；没有时返回 null。
  Future<String?> read(String id);

  Future<void> write(String id, String value);

  Future<void> delete(String id);
}

/// 主机密码在钥匙串里的编号（跨平台一致，用主机 id）。
String hostSecretId(String hostId) => 'finalshell/host/$hostId';

/// 按平台选一个实现。[dataDirectory] 是应用数据目录（Windows 的密文放这里）。
SecretStore systemSecretStore(String dataDirectory) {
  if (Platform.isWindows) return DpapiSecretStore(dataDirectory);
  if (Platform.isMacOS) return MacKeychainSecretStore();
  if (Platform.isLinux) return SecretToolStore();
  return const UnavailableSecretStore('当前平台没有可用的密码保管方式');
}

/// Windows：DPAPI 密文，一个 id 一个文件（文件名是 id 的 base64url）。
class DpapiSecretStore implements SecretStore {
  DpapiSecretStore(this.dataDirectory);

  final String dataDirectory;

  @override
  bool get available => true;

  Directory get _directory =>
      Directory(p.join(dataDirectory, 'FinalShell', 'secrets'));

  File _file(String id) => File(
    p.join(
      _directory.path,
      '${base64Url.encode(utf8.encode(id)).replaceAll('=', '')}.dpapi',
    ),
  );

  @override
  Future<String?> read(String id) async {
    final file = _file(id);
    if (!file.existsSync()) return null;
    try {
      return utf8.decode(
        dpapiUnprotect(base64.decode(file.readAsStringSync())),
      );
    } on Object catch (error) {
      throw SecretStoreException('密码读不出来（$error）');
    }
  }

  @override
  Future<void> write(String id, String value) async {
    try {
      _directory.createSync(recursive: true);
      _file(id)
          .writeAsStringSync(base64.encode(dpapiProtect(utf8.encode(value))));
    } on Object catch (error) {
      throw SecretStoreException('密码保存失败（$error）');
    }
  }

  @override
  Future<void> delete(String id) async {
    final file = _file(id);
    if (file.existsSync()) file.deleteSync();
  }
}

/// macOS：登录钥匙串，走 `security` 命令。密码经 stdin 传入，不出现在命令行。
class MacKeychainSecretStore implements SecretStore {
  static const _service = 'fineshell';

  @override
  bool get available => File('/usr/bin/security').existsSync();

  @override
  Future<String?> read(String id) async {
    final result = await Process.run('/usr/bin/security', [
      'find-generic-password',
      '-s',
      _service,
      '-a',
      id,
      '-w',
    ]);
    if (result.exitCode == 44) return null; // 没找到
    if (result.exitCode != 0) {
      throw SecretStoreException('钥匙串读取失败：${result.stderr}');
    }
    return '${result.stdout}'.replaceFirst(RegExp(r'\r?\n$'), '');
  }

  @override
  Future<void> write(String id, String value) async {
    // 先删再加：`add -U` 在某些系统上会因为已存在而失败。
    await delete(id);
    final result = await Process.run('/usr/bin/security', [
      'add-generic-password',
      '-s',
      _service,
      '-a',
      id,
      '-w',
      value,
    ]);
    if (result.exitCode != 0) {
      throw SecretStoreException('钥匙串保存失败：${result.stderr}');
    }
  }

  @override
  Future<void> delete(String id) async {
    await Process.run('/usr/bin/security', [
      'delete-generic-password',
      '-s',
      _service,
      '-a',
      id,
    ]);
  }
}

/// Linux：Secret Service，走 `secret-tool`。
class SecretToolStore implements SecretStore {
  static const _tool = 'secret-tool';

  @override
  bool get available => _which(_tool) != null;

  static String? _which(String name) {
    final path = Platform.environment['PATH'] ?? '';
    for (final dir in path.split(':')) {
      if (dir.isEmpty) continue;
      final candidate = p.join(dir, name);
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }

  @override
  Future<String?> read(String id) async {
    final tool = _which(_tool);
    if (tool == null) throw const SecretStoreException('本机没有 secret-tool');
    final result = await Process.run(tool, [
      'lookup',
      'service',
      'fineshell',
      'key',
      id,
    ]);
    if (result.exitCode != 0) return null;
    final value = '${result.stdout}'.replaceFirst(RegExp(r'\r?\n$'), '');
    return value.isEmpty ? null : value;
  }

  @override
  Future<void> write(String id, String value) async {
    final tool = _which(_tool);
    if (tool == null) throw const SecretStoreException('本机没有 secret-tool');
    final process = await Process.start(tool, [
      'store',
      '--label=FinalShell 主机密码',
      'service',
      'fineshell',
      'key',
      id,
    ]);
    process.stdin.write(value);
    await process.stdin.close();
    if (await process.exitCode != 0) {
      throw const SecretStoreException('密钥环保存失败');
    }
  }

  @override
  Future<void> delete(String id) async {
    final tool = _which(_tool);
    if (tool == null) return;
    await Process.run(tool, ['clear', 'service', 'fineshell', 'key', id]);
  }
}

/// 没有钥匙环：不保存。
class UnavailableSecretStore implements SecretStore {
  const UnavailableSecretStore(this.reason);

  final String reason;

  @override
  bool get available => false;

  @override
  Future<String?> read(String id) async => null;

  @override
  Future<void> write(String id, String value) async =>
      throw SecretStoreException(reason);

  @override
  Future<void> delete(String id) async {}
}
