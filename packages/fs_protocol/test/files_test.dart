/// 远端路径：Windows 客户端连 Linux 主机时最容易出错的地方。
///
/// 没有一处能用本机的 `package:path` 顶替——那样拼出来的是本机风格的
/// 路径。这里全部按远端报的 `paths` 走。
library;

import 'package:fs_protocol/fs_protocol.dart';
import 'package:test/test.dart';

void main() {
  const posix = RemotePath('posix');
  const windows = RemotePath(r'windows');

  group('posix', () {
    test('拼接', () {
      expect(posix.join('/home/me', 'docs'), '/home/me/docs');
      expect(posix.join('/home/me/', 'docs'), '/home/me/docs');
      expect(posix.join('/', 'etc'), '/etc');
      expect(posix.join('', 'etc'), 'etc');
    });

    test('绝对路径忽略父目录', () {
      expect(posix.join('/home/me', '/etc/passwd'), '/etc/passwd');
    });

    test('joinAll 依次拼接', () {
      expect(posix.joinAll(['/home', 'me', 'docs']), '/home/me/docs');
      expect(posix.joinAll(['/', 'etc']), '/etc');
      expect(posix.joinAll(['', 'a', '', 'b']), 'a/b');
      expect(posix.joinAll(['/home', '/abs', 'x']), '/abs/x');
    });

    test('父目录', () {
      expect(posix.dirname('/home/me/docs'), '/home/me');
      expect(posix.dirname('/home'), '/');
      expect(posix.dirname('/'), '/', reason: '根再往上还是根');
      expect(posix.dirname('/a/b/'), '/a', reason: '尾随斜杠不影响');
    });

    test('文件名', () {
      expect(posix.basename('/home/me/file.txt'), 'file.txt');
      expect(posix.basename('/home/me/'), 'me');
      expect(posix.basename('/'), '');
    });

    test('绝对与根判定', () {
      expect(posix.isAbsolute('/etc'), isTrue);
      expect(posix.isAbsolute('etc'), isFalse);
      expect(posix.isRoot('/'), isTrue);
      expect(posix.isRoot('/home'), isFalse);
    });

    test('~ 展开', () {
      expect(posix.expandHome('~/docs', '/root'), '/root/docs');
      expect(posix.expandHome('~', '/root'), '/root');
      expect(posix.expandHome('/abs', '/root'), '/abs');
      expect(posix.expandHome('rel', '/root'), 'rel');
      expect(posix.expandHome('~/x', null), '~/x');
    });
  });

  group('windows', () {
    test('拼接用反斜杠', () {
      expect(windows.join(r'C:\Users\me', 'docs'), r'C:\Users\me\docs');
      expect(windows.join(r'C:\', 'Windows'), r'C:\Windows');
    });

    test('盘符根不重复加分隔符', () {
      expect(windows.join('C:', 'Windows'), r'C:\Windows');
    });

    test('joinAll 用反斜杠', () {
      expect(
        windows.joinAll([r'C:\', 'Users', 'me', 'docs']),
        r'C:\Users\me\docs',
      );
    });

    test('父目录保留盘符', () {
      expect(windows.dirname(r'C:\Users\me'), r'C:\Users');
      expect(windows.dirname(r'C:\Users'), r'C:\');
      expect(windows.dirname(r'C:\'), r'C:\');
    });

    test('正斜杠也认（Windows 两边都收）', () {
      expect(windows.basename(r'C:/Users/me/a.txt'), 'a.txt');
      expect(windows.dirname(r'C:/Users/me/a.txt'), r'C:/Users/me');
    });

    test('UNC 路径', () {
      expect(windows.isAbsolute(r'\\server\share'), isTrue);
      expect(windows.isAbsolute(r'C:\x'), isTrue);
      expect(windows.isAbsolute('x'), isFalse);
    });

    test('~ 展开用反斜杠', () {
      expect(
        windows.expandHome(r'~\Documents', r'C:\Users\me'),
        r'C:\Users\me\Documents',
      );
    });
  });

  group('跨平台误用', () {
    test('posix 路径在 posix 规则下正确拆分', () {
      expect(posix.basename('/home/me/a'), 'a');
      expect(posix.dirname('/home/me/a'), '/home/me');
      // posix 下反斜杠是普通字符，不是分隔符（Linux 文件名里可以有）。
      const backslashName = r'weird\name';
      expect(
        posix.join('/home/me', backslashName),
        '/home/me/weird\\name',
        reason: 'posix 下反斜杠不触发分隔，原样拼在后面',
      );
      expect(posix.basename('/home/me/weird\\name'), 'weird\\name');
    });

    test('windows 风格路径在 posix 规则下不加反斜杠', () {
      expect(posix.join(r'C:\dir', 'file'), r'C:\dir/file');
    });

    test('Windows 本机的相对路径能拼到远端根下', () {
      // 这是目录上传的实际用法：本机相对路径 `a\b\c.txt`，
      // 按 POSIX 规则拆段后拼到远端。
      const localRelative = r'a\b\c.txt';
      final segments = localRelative.split(RegExp(r'[\\/]'));
      expect(
        posix.joinAll(['/remote/root', ...segments]),
        '/remote/root/a/b/c.txt',
      );
    });
  });

  group('FileEntry', () {
    test('JSON 往返', () {
      final entry = FileEntry(
        name: 'a.txt',
        path: '/home/a.txt',
        isDirectory: false,
        size: 1536,
        modified: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        mode: 0x1A4,
      );
      final back = FileEntry.fromJson(entry.toJson());
      expect(back.name, 'a.txt');
      expect(back.size, 1536);
      expect(back.modified!.millisecondsSinceEpoch, 1700000000000);
      expect(back.mode, 0x1A4);
      expect(back.isDirectory, isFalse);
    });

    test('大小显示', () {
      FileEntry entry(int size) => FileEntry(
        name: 'f',
        path: '/f',
        isDirectory: false,
        size: size,
      );
      expect(entry(0).displaySize, '0 B');
      expect(entry(1023).displaySize, '1023 B');
      expect(entry(1024).displaySize, '1.0 K');
      expect(entry(1536).displaySize, '1.5 K');
      expect(entry(1024 * 1024).displaySize, '1.0 M');
      expect(entry(10 * 1024 * 1024).displaySize, '10 M');
    });

    test('目录不显示大小', () {
      const entry = FileEntry(name: 'd', path: '/d', isDirectory: true);
      expect(entry.displaySize, isEmpty);
    });

    test('缺字段时有安全默认值', () {
      final entry = FileEntry.fromJson(const {'name': 'x'});
      expect(entry.isDirectory, isFalse);
      expect(entry.size, 0);
      expect(entry.modified, isNull);
    });
  });
}
