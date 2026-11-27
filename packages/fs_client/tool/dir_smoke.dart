// 验证目录的递归上传与下载。
//
//   dart run tool/dir_smoke.dart <主机> <agent 路径>
import 'dart:async';
import 'dart:convert';
import 'dart:io';


import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> args) async {
  final host = args[0];
  final agentPath = args[1];

  var failures = 0;
  void check(String name, bool ok, [String? detail]) {
    stdout.writeln(
      '  ${ok ? 'ok  ' : 'FAIL'}  $name${ok || detail == null ? '' : ' — $detail'}',
    );
    if (!ok) failures++;
  }

  final process = await Process.start('ssh', [
    '-T', '-e', 'none', '-o', 'BatchMode=no', '-o', 'ConnectTimeout=25',
    host, '--', agentPath,
  ]);
  final client = AgentClient(ChannelLink(
    input: process.stdout.cast<List<int>>(),
    write: (b) => process.stdin.add(b),
    close: () => process.kill(),
  ));
  process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((_) {});

  // 本机临时目录
  final local = Directory.systemTemp.createTempSync('fs_dir_');
  try {
    await client.connect();
    check('握手', true);

    // 造一个三层目录树
    Directory('${local.path}/a/b').createSync(recursive: true);
    File('${local.path}/top.txt').writeAsStringSync('top');
    File('${local.path}/a/mid.txt').writeAsStringSync('mid');
    final deep = File('${local.path}/a/b/deep.bin')
      ..writeAsBytesSync(List.generate(5000, (i) => i & 0xFF));

    final home = client.home ?? '/tmp';
    final remoteRoot = client.paths.join(
      home,
      '.fs-dir-${DateTime.now().microsecondsSinceEpoch}',
    );

    // 上传：按照文件管理器里的逻辑
    await client.makeDirectory(remoteRoot);
    var uploaded = 0;
    for (final entity in local.listSync(recursive: true)) {
      // 剪掉前导分隔符。字符类里要同时含反斜杠与斜杠：Windows 的相对
      // 路径以 `\` 开头，只匹配 `/` 会剪不掉，`join` 之后就拼错了。
      // 用 p.split 按本机规则拆段，再由 RemotePath 拼回去。
      // 手工 substring + 正则剪前导分隔符在 Windows 上会漏掉
      // `\`（RegExp 的字符类里只写了 `/`），路径就拼歪了。
      final relative = p.split(
        p.relative(entity.path, from: local.path),
      );
      final target = client.paths.joinAll([remoteRoot, ...relative]);
      if (entity is Directory) {
        await client.makeDirectory(target);
      } else if (entity is File) {
        final size = await entity.length();
        await client.upload(target, entity.openRead(), size: size);
        uploaded++;
      }
    }
    check('上传 3 个文件', uploaded == 3, '$uploaded 个');

    // 核对远端
    final seen = <String>[];
    await client.walk(remoteRoot, (entry) {
      if (!entry.isDirectory) seen.add(entry.name);
    });
    check('远端看到全部文件',
        seen.toSet().containsAll(['top.txt', 'mid.txt', 'deep.bin']),
        seen.join(', '));

    // 下载回另一个目录
    final downloaded = Directory('${local.path}_back')..createSync(recursive: true);
    final entries = <({String path, bool isDirectory})>[];
    await client.walk(remoteRoot, (entry) {
      entries.add((path: entry.path, isDirectory: entry.isDirectory));
    });
    var downloads = 0;
    for (final entry in entries) {
      final relative = p.posix.relative(entry.path, from: remoteRoot);
      final target = relative == '.'
          ? downloaded.path
          : p.join(downloaded.path, p.joinAll(relative.split('/')));
      if (entry.isDirectory) {
        Directory(target).createSync(recursive: true);
      } else {
        final bytes = await client.readStream(entry.path);
        File(target).writeAsBytesSync(bytes);
        downloads++;
      }
    }
    check('下载 3 个文件', downloads == 3, '$downloads 个');

    // 内容一致
    final deepBack = File(
      '${downloaded.path}${Platform.pathSeparator}a'
      '${Platform.pathSeparator}b${Platform.pathSeparator}deep.bin',
    );
    check('深层文件内容一致',
        deepBack.existsSync() && _same(deepBack.readAsBytesSync(), deep.readAsBytesSync()));

    await client.delete(remoteRoot, recursive: true);
    downloaded.deleteSync(recursive: true);
    check('清理', true);
  } on Object catch (error, stack) {
    check('目录测试', false, '$error');
    stderr.writeln(stack);
  } finally {
    local.deleteSync(recursive: true);
    await client.close();
    process.kill();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}