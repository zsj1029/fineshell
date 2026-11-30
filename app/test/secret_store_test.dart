import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fineshell/security/secret_store.dart';
import 'package:fineshell/security/windows_dpapi.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Windows DPAPI', () {
    test('加密后能解回原文，且密文与原文不同', () {
      if (!Platform.isWindows) {
        markTestSkipped('DPAPI 只在 Windows 上');
        return;
      }
      final plain = utf8.encode('s3cret-密码-123');
      final encrypted = dpapiProtect(Uint8List.fromList(plain));
      expect(encrypted, isNot(equals(plain)));
      expect(utf8.decode(dpapiUnprotect(encrypted)), 's3cret-密码-123');
    });

    test('垃圾数据解不开时抛异常', () {
      if (!Platform.isWindows) {
        markTestSkipped('DPAPI 只在 Windows 上');
        return;
      }
      expect(
        () => dpapiUnprotect(Uint8List.fromList([1, 2, 3, 4])),
        throwsA(isA<SecretStoreException>()),
      );
    });

    test('文件存储：写入后读得出，删除后读不到', () async {
      if (!Platform.isWindows) {
        markTestSkipped('DPAPI 只在 Windows 上');
        return;
      }
      final dir = Directory.systemTemp.createTempSync('fs-secret-');
      try {
        final store = DpapiSecretStore(dir.path);
        expect(store.available, isTrue);
        const id = 'finalshell/host/abc';
        expect(await store.read(id), isNull);

        await store.write(id, 'pass-1');
        expect(await store.read(id), 'pass-1');

        // 文件里不是明文。
        final files = Directory('${dir.path}/FinalShell/secrets').listSync();
        final content = File(files.single.path).readAsStringSync();
        expect(content.contains('pass-1'), isFalse);

        await store.write(id, 'pass-2');
        expect(await store.read(id), 'pass-2');

        await store.delete(id);
        expect(await store.read(id), isNull);
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  test('主机密码的编号稳定，不同主机不同', () {
    expect(hostSecretId('abc'), 'finalshell/host/abc');
    expect(hostSecretId('abc') == hostSecretId('def'), isFalse);
  });
}
