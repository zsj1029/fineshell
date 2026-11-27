@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

import 'harness.dart';

/// 文件 API 走完整链路：客户端 → 协议 → agent → 真实文件系统。
void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('fs_client_files_'));
  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  String path(String name) => '${temp.path}${Platform.pathSeparator}$name';

  test('握手后拿到家目录与路径规则', () async {
    final pair = LinkedPair();
    final hello = await pair.client.connect();

    expect(hello.capabilities, contains('fs.v1'));
    expect(pair.client.home, isNotEmpty);
    expect(
      pair.client.paths.style,
      Platform.isWindows ? 'windows' : 'posix',
    );
    await pair.client.close();
  });

  test('写 → 读 → 列 → 改 → 删', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final file = path('a.txt');
    final bytes = Uint8List.fromList(utf8.encode('中文 hello'));
    await pair.client.write(file, bytes);

    expect(await pair.client.read(file), bytes);

    final entries = await pair.client.list(temp.path);
    expect(entries.map((e) => e.name), contains('a.txt'));
    final entry = entries.firstWhere((e) => e.name == 'a.txt');
    expect(entry.size, bytes.length);
    expect(entry.isDirectory, isFalse);

    final renamed = path('b.txt');
    await pair.client.rename(file, renamed);
    expect((await pair.client.stat(renamed)).name, 'b.txt');
    expect(
      (await pair.client.list(temp.path)).map((e) => e.name),
      isNot(contains('a.txt')),
    );

    await pair.client.delete(renamed);
    expect(
      (await pair.client.list(temp.path)).map((e) => e.name),
      isNot(contains('b.txt')),
    );

    await pair.client.close();
  });

  test('建目录、递归删除', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final nested = pair.client.paths.join(
      temp.path,
      'a${pair.client.paths.separator}b',
    );
    await pair.client.makeDirectory(nested);
    expect(Directory(nested).existsSync(), isTrue);

    await pair.client.write(
      pair.client.paths.join(nested, 'f.txt'),
      Uint8List.fromList([1, 2, 3]),
    );
    // 不递归时报错，递归成功。
    await expectLater(
      pair.client.delete(nested),
      throwsA(isA<Exception>()),
    );
    await pair.client.delete(nested, recursive: true);
    expect(Directory(nested).existsSync(), isFalse);

    await pair.client.close();
  });

  test('不存在的路径给出可辨认的错误类型', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    await expectLater(
      pair.client.list(path('nope')),
      throwsA(isA<FileNotFoundFailure>()),
    );
    await expectLater(
      pair.client.read(path('nope.txt')),
      throwsA(isA<FileNotFoundFailure>()),
    );

    await pair.client.close();
  });

  test('二进制内容原样往返', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    // 覆盖 0x00 与 0xFF，确认 base64 路径不丢字节。
    final bytes = Uint8List.fromList(List.generate(256, (i) => i));
    await pair.client.write(path('all-bytes.bin'), bytes);
    expect(await pair.client.read(path('all-bytes.bin')), bytes);

    await pair.client.close();
  });

  test('路径工具按远端规则拼接', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    final paths = pair.client.paths;

    final joined = paths.join(temp.path, 'x');
    expect(joined, path('x'));
    expect(paths.dirname(joined), temp.path);
    expect(paths.basename(joined), 'x');

    await pair.client.close();
  });
}
