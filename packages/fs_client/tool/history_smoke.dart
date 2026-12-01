// 真机验证：history.list 能读到远端 shell 历史。
//
//   dart run tool/history_smoke.dart <主机> <agent 路径>
import 'dart:convert';
import 'dart:io';

import 'package:fs_client/fs_client.dart';
import 'package:fs_protocol/fs_protocol.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('用法：dart run tool/history_smoke.dart <主机> <agent 路径>');
    exit(64);
  }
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
    '-T',
    '-e',
    'none',
    '-o',
    'BatchMode=no',
    '-o',
    'ConnectTimeout=25',
    host,
    '--',
    agentPath,
  ]);
  final client = AgentClient(
    ChannelLink(
      input: process.stdout.cast<List<int>>(),
      write: (bytes) {
        try {
          process.stdin.add(bytes);
        } on Object {
          // 管道已关。
        }
      },
      close: () => process.kill(),
    ),
  );
  process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen((_) {});

  try {
    await client.connect().timeout(const Duration(seconds: 30));
    final snapshot = await client.history();

    check('能取到历史', snapshot.commands.isNotEmpty,
        '${snapshot.commands.length} 条');
    check('识别出了 shell', snapshot.shell != null, snapshot.shell);
    check('给出了文件路径', snapshot.path != null, snapshot.path);
    check(
      '没有跳过的空字符串',
      snapshot.commands.every((c) => c.trim().isNotEmpty),
    );
    check(
      '没有 #<epoch> 时间戳行被当成命令',
      snapshot.commands.every((c) => !RegExp(r'^#\d{9,}$').hasMatch(c)),
    );

    stdout.writeln('');
    stdout.writeln('shell=${snapshot.shell} path=${snapshot.path}');
    stdout.writeln('最后 10 条：');
    for (final command in snapshot.commands.skip(
      snapshot.commands.length > 10 ? snapshot.commands.length - 10 : 0,
    )) {
      stdout.writeln('  $command');
    }
  } on Object catch (error) {
    stderr.writeln('失败：$error');
    failures++;
  } finally {
    await client.close();
    process.kill();
  }

  stdout.writeln('');
  stdout.writeln(failures == 0 ? '全部通过' : '$failures 项失败');
  exit(failures == 0 ? 0 : 1);
}
