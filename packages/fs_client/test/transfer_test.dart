@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

import 'harness.dart';

/// 分块传输：走完整链路，文件落在真实磁盘上。
void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('fs_transfer_'));
  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  String path(String name) => '${temp.path}${Platform.pathSeparator}$name';

  test('2 MB 文件：分块上传后逐字节一致', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    // 用非重复内容，避免「大小对但内容错」也能通过。
    final payload = Uint8List.fromList(
      List.generate(2 * 1024 * 1024, (i) => (i * 31 + i ~/ 251) & 0xFF),
    );

    final progress = <int>[];
    await pair.client.upload(
      path('big.bin'),
      Stream.value(payload),
      size: payload.length,
      onProgress: (sent, total) => progress.add(sent),
    );

    expect(progress, isNotEmpty, reason: '应该有进度回调');
    expect(progress.last, payload.length);

    final back = await pair.client.readStream(path('big.bin'));
    expect(back.length, payload.length);
    expect(_same(back, payload), isTrue);

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('分块读的进度回调', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    final payload = Uint8List.fromList(
      List.generate(1200 * 1024, (i) => i & 0xFF),
    );
    await pair.client.upload(path('p.bin'), Stream.value(payload));

    final progress = <(int, int)>[];
    final back = await pair.client.readStream(
      path('p.bin'),
      onProgress: (received, total) => progress.add((received, total)),
    );

    expect(back.length, payload.length);
    expect(progress.every((p) => p.$2 == payload.length), isTrue,
        reason: '每块都应带上总大小');
    expect(progress.last.$1, payload.length, reason: '最后一块等于总长');

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('上传中途失败不留半个文件', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    // 一个会中途抛错的源。
    Stream<List<int>> failing() async* {
      yield Uint8List.fromList(List.filled(600 * 1024, 1));
      throw StateError('模拟传输中断');
    }

    await expectLater(
      pair.client.upload(path('broken.bin'), failing()),
      throwsA(isA<Object>()),
    );

    // 目标文件不该存在，临时文件也该被清掉。
    expect(File(path('broken.bin')).existsSync(), isFalse);
    expect(File('${path('broken.bin')}.fs-part').existsSync(), isFalse);

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('递归遍历目录', () async {
    final pair = LinkedPair();
    await pair.client.connect();

    // 造三层目录。
    final deep = pair.client.paths.join(
      pair.client.paths.join(
        pair.client.paths.join(temp.path, 'a'),
        'b',
      ),
      'c',
    );
    await pair.client.makeDirectory(deep);
    await pair.client.write(
      pair.client.paths.join(temp.path, 'top.txt'),
      Uint8List.fromList([1]),
    );
    await pair.client.write(
      pair.client.paths.join(deep, 'deep.txt'),
      Uint8List.fromList([2, 3]),
    );

    final seen = <String>[];
    await pair.client.walk(temp.path, (entry) {
      seen.add(entry.name);
    });

    expect(seen, contains('top.txt'));
    expect(seen, contains('deep.txt'));
    expect(seen, contains('a'));
    expect(seen, contains('b'));
    expect(seen, contains('c'));

    await pair.client.close();
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('不存在的路径在流式读时报 FileNotFound', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    await expectLater(
      pair.client.readStream(path('nope.bin')),
      throwsA(isA<FileNotFoundFailure>()),
    );
    await pair.client.close();
  });

  test('小文件仍可用一次性 read/write（两条路并存）', () async {
    final pair = LinkedPair();
    await pair.client.connect();
    final bytes = Uint8List.fromList(utf8.encode('small'));
    await pair.client.write(path('s.txt'), bytes);
    expect(await pair.client.read(path('s.txt')), bytes);
    await pair.client.close();
  });
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
