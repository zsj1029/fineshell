import 'package:fs_agent/src/collectors.dart';
import 'package:fs_agent/src/metrics.dart';
import 'package:test/test.dart';

/// 真实 `/proc/stat` 的头两行：汇总行 + 第一个核。
const _head = [
  'cpu  83129264 99282 56601139 31377134673 2049644 0 3228178 0 0 0',
  'cpu0 3452856 3877 2355141 1307368930 85196 0 133425 0 0 0',
  'cpu1 3462123 4130 2351478 1307373916 85864 0 132174 0 0 0',
];

void main() {
  group('核心数', () {
    test('只数 cpuN 行，汇总行 cpu 不算（24 核不能显示成 25）', () {
      final lines = <String>[
        'cpu  1 2 3 4 5 6 7 8 9 10',
        for (var i = 0; i < 24; i++) 'cpu$i 1 2 3 4 5 6 7 8 9 10',
        'intr 12345 0 0',
        'ctxt 999',
      ];
      expect(countCores(lines), 24);
    });

    test('真实的三行样例：2 个核', () {
      expect(countCores(_head), 2);
    });

    test('没有 cpuN 行时是 0（由调用方兜底成 1）', () {
      expect(countCores(['cpu  1 2 3 4', 'intr 0']), 0);
    });

    test('cpu_idle 这类扩展行不算核心', () {
      expect(
        countCores(['cpu  1 2', 'cpu0 1 2', 'cpu_idle 1 2', 'cpufreq 3']),
        1,
      );
    });
  });

  group('采集器间隔（回归：磁盘被当成每秒采）', () {    final start = DateTime(2026, 1, 1);

    bool due(Duration interval, Duration ceiling, Duration elapsed) =>
        collectorDue(
          now: start.add(elapsed),
          lastAt: start,
          interval: interval,
          ceiling: ceiling,
        );

    test('磁盘 30 秒：客户端要 1 秒刷新，也不能每秒采', () {
      const disk = Duration(seconds: 30);
      const oneSecond = Duration(seconds: 1);
      expect(due(disk, oneSecond, const Duration(seconds: 1)), isFalse);
      expect(due(disk, oneSecond, const Duration(seconds: 29)), isFalse);
      expect(due(disk, oneSecond, const Duration(seconds: 30)), isTrue);
    });

    test('CPU 1 秒：按客户端节奏每秒采', () {
      const cpu = Duration(seconds: 1);
      const oneSecond = Duration(seconds: 1);
      expect(due(cpu, oneSecond, const Duration(milliseconds: 500)), isFalse);
      expect(due(cpu, oneSecond, const Duration(seconds: 1)), isTrue);
    });

    test('客户端要 5 秒、采集器 1 秒：取较大值，5 秒一次', () {
      expect(
        due(const Duration(seconds: 1), const Duration(seconds: 5),
            const Duration(seconds: 3)),
        isFalse,
      );
      expect(
        due(const Duration(seconds: 1), const Duration(seconds: 5),
            const Duration(seconds: 5)),
        isTrue,
      );
    });
  });

  group('磁盘挂载过滤（回归：/dev、/run 混进磁盘表）', () {
    test('tmpfs / devtmpfs 被排除', () {
      expect(isPseudoFileSystem('tmpfs'), isTrue);
      expect(isPseudoFileSystem('devtmpfs'), isTrue);
      expect(isPseudoFileSystem('overlay'), isTrue);
      expect(isPseudoFileSystem('proc'), isTrue);
    });

    test('真实文件系统保留', () {
      expect(isPseudoFileSystem('ext4'), isFalse);
      expect(isPseudoFileSystem('xfs'), isFalse);
      expect(isPseudoFileSystem('btrfs'), isFalse);
      expect(isPseudoFileSystem('zfs'), isFalse);
    });

    test('容器 / snap 的分层挂载是噪音', () {
      expect(isNoiseMount('/snap/core/1234'), isTrue);
      expect(isNoiseMount('/var/lib/docker/overlay2/abc'), isTrue);
      expect(isNoiseMount('/var/lib/kubelet/pods/x'), isTrue);
    });

    test('普通挂载点不是噪音', () {
      expect(isNoiseMount('/'), isFalse);
      expect(isNoiseMount('/boot'), isFalse);
      expect(isNoiseMount('/home'), isFalse);
      expect(isNoiseMount('/data'), isFalse);
    });
  });
}
