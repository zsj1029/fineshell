import 'dart:io';

import 'package:fs_agent/src/procfs.dart';
import 'package:fs_agent/src/processes.dart';
import 'package:test/test.dart';

/// 一行真实的 `/proc/<pid>/stat`：字段齐全（字段 3 起：state … rss）。
/// 取 utime=5、stime=7、threads=4、rss=321 页。
String _statLine(
  String comm, {
  int pid = 4242,
  int utime = 5,
  int stime = 7,
  int rss = 321,
  int startTime = 123456,
}) =>
    '$pid ($comm) S 1 4242 4242 0 -1 4194560 1234 0 0 0 '
    '$utime $stime 0 0 20 0 4 0 $startTime 888888 $rss 18446744073709551615 '
    '0 0 0 0 0 0 0 0 0 0 0 0 17 3 0 0 0 0 0\n';

void main() {
  group('/proc/<pid>/stat', () {
    test('普通进程：comm、utime、stime、线程数、rss', () {
      final stat = parseStatLine(_statLine('nginx'))!;
      expect(stat.pid, 4242);
      expect(stat.comm, 'nginx');
      expect(stat.state, 'S');
      expect(stat.utime, 5);
      expect(stat.stime, 7);
      expect(stat.cpuTicks, 12);
      expect(stat.threads, 4);
      expect(stat.rssPages, 321);
    });

    test('starttime 取字段 22：pid 复用时要靠它区分新旧进程', () {
      // 样例里字段 22 的值。
      expect(parseStatLine(_statLine('nginx'))!.startTime, 123456);
      final reused = _statLine('nginx').replaceFirst('123456', '999999');
      expect(parseStatLine(reused)!.startTime, 999999);
    });

    test('comm 里有空格和括号也能切开（按最后一个右括号）', () {
      final stat = parseStatLine(_statLine('my app (x)'))!;
      expect(stat.comm, 'my app (x)');
      expect(stat.cpuTicks, 12);
    });

    test('格式不对返回 null', () {
      expect(parseStatLine('garbage'), isNull);
      expect(parseStatLine('1 (x) S'), isNull);
    });
  });

  test('/proc/<pid>/status 的 Uid 行取真实 uid', () {
    const status =
        'Name:\tsshd\nState:\tS\nUid:\t0\t0\t0\t0\nGid:\t0\t0\t0\t0\n';
    expect(parseStatusUid(status), 0);
    expect(parseStatusUid('Name:\tx\n'), isNull);
  });

  test('/etc/passwd 解析成 uid → 用户名', () {
    const passwd =
        'root:x:0:0:root:/root:/bin/bash\n'
        'www-data:x:33:33:www-data:/var/www:/usr/sbin/nologin\n'
        'deploy:x:1000:1000::/home/deploy:/bin/bash\n';
    final names = parsePasswd(passwd);
    expect(names[0], 'root');
    expect(names[33], 'www-data');
    expect(names[1000], 'deploy');
  });

  group('/proc/self/mounts', () {
    const mounts = r'''
/dev/sda2 / ext4 rw,relatime 0 0
tmpfs /run tmpfs rw,nosuid 0 0
/dev/sdb1 /mnt/my\040disk xfs rw 0 0
overlay /var/lib/docker/overlay2/abc/merged overlay rw 0 0
''';

    test('解析设备、挂载点、文件系统类型', () {
      final list = parseMounts(mounts);
      expect(list, hasLength(4));
      expect(list.first.device, '/dev/sda2');
      expect(list.first.mountPoint, '/');
      expect(list.first.fileSystem, 'ext4');
    });

    test('八进制转义还原成空格', () {
      final disk = parseMounts(mounts)
          .firstWhere((m) => m.device == '/dev/sdb1');
      expect(disk.mountPoint, '/mnt/my disk');
    });

    test('转义表：制表、换行、反斜杠', () {
      expect(unescapeMountPath(r'/a\011b'), '/a\tb');
      expect(unescapeMountPath(r'/a\012b'), '/a\nb');
      expect(unescapeMountPath(r'/a\134b'), r'/a\b');
      expect(unescapeMountPath('/plain'), '/plain');
    });
  });

  test('磁盘使用率与 df 同口径：已用 / (已用 + 可用)，向上取整', () {
    // 总 100、空闲 40、可用 30 → 已用 60，分母 90 → 66.7%，向上取整 67。
    expect(diskPercent(total: 100, free: 40, available: 30), 67);
    // 与真机 df 对过的数：84.14% 显示 85%，1.19% 显示 2%。
    expect(
      diskPercent(
        total: 982862268 * 1024,
        free: 197913900 * 1024,
        available: 147913568 * 1024,
      ),
      85,
    );
    expect(
      diskPercent(
        total: 523248 * 1024,
        free: 517016 * 1024,
        available: 517016 * 1024,
      ),
      2,
    );
    expect(diskPercent(total: 0, free: 0, available: 0), 0);
    expect(diskPercent(total: 100, free: 100, available: 0), 0);
  });

  group('用临时目录模拟 /proc', () {
    late Directory root;

    setUp(() {
      root = Directory.systemTemp.createTempSync('fs-proc-');
      _makeProc(root, 100, 'sshd', uid: 0, utime: 50, stime: 50, rss: 100);
      _makeProc(
        root,
        200,
        'python3',
        uid: 1000,
        utime: 10,
        stime: 10,
        rss: 500,
      );
    });

    tearDown(() => root.deleteSync(recursive: true));

    test('按内存排序，名称|命令行与用户都对', () {
      final service = ProcessService(fs: ProcFs(root: root.path));
      final processes = service.read();
      expect(processes.map((p) => p.pid), [200, 100]);
      final python = processes.first;
      expect(python.user, '1000'); // 没有 /etc/passwd 时显示 uid
      expect(python.command, 'python3|python3 -m http.server 8000');
      expect(python.memory, 500 * Libc.pageSize());
      // 有 /proc/<pid>/exe 链接时用链接目标；没有（Windows 造不出来）时退到命令行第一个词。
      expect(
        python.executable,
        Platform.isWindows ? 'python3' : '/usr/bin/python3',
      );
    });

    test('第二次采样按 stat 的差值算 CPU', () async {
      final service = ProcessService(fs: ProcFs(root: root.path));
      service.read(); // 第一次：没有基准，CPU 全是 0
      _makeProc(root, 100, 'sshd', uid: 0, utime: 150, stime: 150, rss: 100);
      final processes = service.read(sort: 'cpu');
      final sshd = processes.firstWhere((p) => p.pid == 100);
      // 两次之间加了 200 个滴答；CLK_TCK 按 100 算，用时极短，占用很高，
      // 这里只断言非零且方向正确，具体值取决于实际经过时间。
      expect(sshd.cpu, greaterThan(0));
    });

    test('limit 截断', () {
      final service = ProcessService(fs: ProcFs(root: root.path));
      expect(service.read(limit: 1), hasLength(1));
    });

    test('内核线程没有 cmdline 时用 comm 当命令', () {
      final dir = Directory('${root.path}/300')..createSync();
      File('${dir.path}/stat')
          .writeAsStringSync(_statLine('kthreadd', pid: 300));
      File('${dir.path}/cmdline').writeAsBytesSync(const []);
      File('${dir.path}/status').writeAsStringSync('Uid:\t0\t0\t0\t0\n');
      final service = ProcessService(fs: ProcFs(root: root.path));
      final thread = service.read().firstWhere((p) => p.pid == 300);
      expect(thread.command, 'kthreadd');
    });

    test('每次采样都重新读命令行（不做缓存：缓存会把堆撑大）', () {
      final service = ProcessService(fs: ProcFs(root: root.path));
      expect(
        service.read().firstWhere((p) => p.pid == 200).command,
        'python3|python3 -m http.server 8000',
      );

      // 删掉 cmdline：下一次采样读不到，命令退化成 comm。说明没有缓存旧值。
      File('${root.path}/200/cmdline').deleteSync();
      final second = service.read().firstWhere((p) => p.pid == 200);
      expect(second.command, 'python3');
    });
  });
}

/// 造一个 `/proc/<pid>` 目录：stat、status、cmdline。
void _makeProc(
  Directory root,
  int pid,
  String comm, {
  required int uid,
  required int utime,
  required int stime,
  required int rss,
  int startTime = 123456,
}) {
  final dir = Directory('${root.path}/$pid')..createSync();
  File('${dir.path}/stat').writeAsStringSync(
    _statLine(
      comm,
      pid: pid,
      utime: utime,
      stime: stime,
      rss: rss,
      startTime: startTime,
    ),
  );
  File('${dir.path}/status')
      .writeAsStringSync('Name:\t$comm\nUid:\t$uid\t$uid\t$uid\t$uid\n');
  File('${dir.path}/cmdline').writeAsBytesSync(
    (comm == 'sshd'
            ? 'sshd\u0000-D\u0000'
            : 'python3\u0000-m http.server 8000\u0000')
        .codeUnits,
  );
  // /proc/<pid>/exe 是软链接；Windows 上创建链接要开发者模式，跳过。
  if (!Platform.isWindows) {
    Link('${dir.path}/exe').createSync('/usr/bin/$comm');
  }
}
