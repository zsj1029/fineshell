/// 文件服务：真实文件系统操作。用临时目录，不碰用户文件。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fs_agent/fs_agent.dart';
import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late FileService files;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('fs_files_');
    files = FileService(maxReadBytes: 1 << 20);
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  String path(String name) => '${temp.path}${Platform.pathSeparator}$name';

  group('list', () {
    test('目录在前，同类按名字排（不分大小写）', () async {
      Directory(path('zdir')).createSync();
      Directory(path('Adir')).createSync();
      File(path('b.txt')).writeAsStringSync('x');
      File(path('A.txt')).writeAsStringSync('x');

      final listing = await files.list({'path': temp.path}) as Map;
      final entries = (listing['entries'] as List)
          .cast<Map>()
          .map((e) => e['name'] as String)
          .toList();
      expect(entries, ['Adir', 'zdir', 'A.txt', 'b.txt']);
    });

    test('文件带大小、目录大小为 0', () async {
      File(path('f.txt')).writeAsStringSync('hello');
      Directory(path('d')).createSync();
      final listing = await files.list({'path': temp.path}) as Map;
      final byName = {
        for (final entry in (listing['entries'] as List).cast<Map>())
          entry['name']: FileEntry.fromJson(entry.cast<String, Object?>()),
      };
      expect(byName['f.txt']!.size, 5);
      expect(byName['f.txt']!.isDirectory, isFalse);
      expect(byName['d']!.isDirectory, isTrue);
      expect(byName['d']!.size, 0);
    });

    test('不存在的目录报 FileNotFound', () async {
      await expectLater(
        files.list({'path': path('nope')}),
        throwsA(isA<FileNotFoundFailure>()),
      );
    });

    test('传文件而不是目录时报 NotADirectory', () async {
      final file = File(path('f.txt'))..writeAsStringSync('x');
      await expectLater(
        files.list({'path': file.path}),
        throwsA(
          isA<PathIsDirectoryFailure>(),
        ),
      );
    });

    test('缺少 path 报参数错误', () async {
      await expectLater(
        files.list(const <String, Object?>{}),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcError.invalidParams,
          ),
        ),
      );
    });

    test('参数不是对象时报错', () async {
      await expectLater(
        files.list('nope'),
        throwsA(isA<RpcError>()),
      );
    });
  });

  group('read / write', () {
    test('写入后读回，内容一致（含二进制与中文）', () async {
      final bytes = Uint8List.fromList([
        ...utf8.encode('中文内容'),
        0x00,
        0xFF,
        0x7F,
      ]);
      await files.write({'path': path('bin.dat'), 'data': base64Encode(bytes)});

      final result =
          await files.read({'path': path('bin.dat')}) as Map<String, Object?>;
      expect(result['size'], bytes.length);
      expect(base64Decode(result['data']! as String), bytes);
    });

    test('写入时创建父目录', () async {
      final nested = path('a${Platform.pathSeparator}b'
          '${Platform.pathSeparator}c.txt');
      await files.write({'path': nested, 'data': base64Encode([1, 2])});
      expect(File(nested).existsSync(), isTrue);
    });

    test('写入是原子的：覆盖时不留 .fs-tmp', () async {
      final file = path('f.txt');
      await files.write({'path': file, 'data': base64Encode([1])});
      await files.write({'path': file, 'data': base64Encode([2, 3])});
      expect(File('$file.fs-tmp').existsSync(), isFalse);
      expect(File(file).readAsBytesSync(), [2, 3]);
    });

    test('过量读取报 FileTooLarge 并带回大小', () async {
      final small = FileService(maxReadBytes: 10);
      File(path('big.bin')).writeAsBytesSync(List.filled(100, 0));
      await expectLater(
        small.read({'path': path('big.bin')}),
        throwsA(
          isA<FileTooLargeFailure>().having((e) => e.size, 'size', 100),
        ),
      );
    });

    test('非法 base64 报参数错误', () async {
      await expectLater(
        files.write({'path': path('x'), 'data': '!!!'}),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            RpcError.invalidParams,
          ),
        ),
      );
    });

    test('读不存在的文件报 FileNotFound', () async {
      await expectLater(
        files.read({'path': path('nope')}),
        throwsA(
          isA<FileNotFoundFailure>(),
        ),
      );
    });
  });

  group('mkdir / rename / delete', () {
    test('mkdir 递归创建', () async {
      final target = path('x${Platform.pathSeparator}y'
          '${Platform.pathSeparator}z');
      await files.mkdir({'path': target});
      expect(Directory(target).existsSync(), isTrue);
    });

    test('rename 文件', () async {
      File(path('a.txt')).writeAsStringSync('1');
      await files.rename({'from': path('a.txt'), 'to': path('b.txt')});
      expect(File(path('a.txt')).existsSync(), isFalse);
      expect(File(path('b.txt')).readAsStringSync(), '1');
    });

    test('rename 目录', () async {
      Directory(path('d')).createSync();
      await files.rename({'from': path('d'), 'to': path('e')});
      expect(Directory(path('e')).existsSync(), isTrue);
    });

    test('rename 不存在的项报 FileNotFound', () async {
      await expectLater(
        files.rename({'from': path('nope'), 'to': path('x')}),
        throwsA(
          isA<FileNotFoundFailure>(),
        ),
      );
    });

    test('delete 文件', () async {
      File(path('a.txt')).writeAsStringSync('1');
      await files.delete({'path': path('a.txt')});
      expect(File(path('a.txt')).existsSync(), isFalse);
    });

    test('delete 非空目录不递归时报错', () async {
      final directory = Directory(path('d'))..createSync();
      File('${directory.path}${Platform.pathSeparator}f')
          .writeAsStringSync('1');
      await expectLater(
        files.delete({'path': directory.path}),
        throwsA(isA<Exception>()),
      );
      expect(directory.existsSync(), isTrue);
    });

    test('delete 递归删目录', () async {
      final directory = Directory(path('d'))..createSync();
      File('${directory.path}${Platform.pathSeparator}f')
          .writeAsStringSync('1');
      await files.delete({'path': directory.path, 'recursive': true});
      expect(directory.existsSync(), isFalse);
    });
  });

  group('stat', () {
    test('文件信息', () async {
      File(path('f.txt')).writeAsStringSync('12345');
      final raw = await files.stat({'path': path('f.txt')});
      final entry = FileEntry.fromJson((raw as Map).cast<String, Object?>());
      expect(entry.name, 'f.txt');
      expect(entry.size, 5);
      expect(entry.isDirectory, isFalse);
      expect(entry.modified, isNotNull);
    });

    test('不存在报 FileNotFound', () async {
      await expectLater(
        files.stat({'path': path('nope')}),
        throwsA(
          isA<FileNotFoundFailure>(),
        ),
      );
    });
  });

  group('environment', () {
    test('给出家目录与路径风格', () {
      final environment = FileService.environment();
      expect(environment['home'], isNotEmpty);
      expect(
        environment['paths'],
        Platform.isWindows ? 'windows' : 'posix',
      );
    });
  });
}
