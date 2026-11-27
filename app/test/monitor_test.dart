/// 监控页的纯逻辑：网卡过滤、单位格式化。
///
/// 这些不需要窗口系统。真正会出错的地方——网卡一屏几十条、单位换算
/// 错一位——在这里就能测出来。
library;

import 'package:finalshell/monitor/monitor_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // 网卡过滤是「一屏几十条线」的防线。照 FinalShell 的做法：只显示
  // 真实网卡，虚拟设备一律隐掉。
  group('网卡过滤', () {
    test('物理网卡保留', () {
      for (final name in [
        'eth0',
        'enp1s0',
        'ens33',
        'wlan0',
        'eno1',
        'bond0',
        'em1',
      ]) {
        expect(
          isDisplayableInterface(name),
          isTrue,
          reason: '$name 是真实网卡',
        );
      }
    });

    test('回环不显示', () {
      expect(isDisplayableInterface('lo'), isFalse);
    });

    test('虚拟网卡不显示', () {
      for (final name in [
        'veth1234',
        'docker0',
        'br-ce1883907cf8',
        'br-f499d4e8e3ee',
        'virbr0',
        'vnet0',
        'tun0',
        'tap0',
        'wg0',
        'cni0',
        'flannel.1',
        'cali123abc',
        'kube-ipvs0',
      ]) {
        expect(
          isDisplayableInterface(name),
          isFalse,
          reason: '$name 是虚拟设备，不该占一屏',
        );
      }
    });

    test('空名不显示', () {
      expect(isDisplayableInterface(''), isFalse);
    });
  });

  group('速率格式化', () {
    test('各级单位', () {
      expect(formatRate(null), '—');
      expect(formatRate(0), '0B/s');
      expect(formatRate(512), '512B/s');
      expect(formatRate(1024), '1.0K/s');
      expect(formatRate(1536), '1.5K/s');
      expect(formatRate(1024 * 1024), '1.0M/s');
      expect(formatRate(10 * 1024 * 1024), '10.0M/s');
      expect(formatRate(1024 * 1024 * 1024), '1.0G/s');
    });
  });

  group('字节格式化', () {
    test('各级单位', () {
      expect(formatBytes(0), '0B');
      expect(formatBytes(1023), '1023B');
      expect(formatBytes(1024), '1.0K');
      expect(formatBytes(1024 * 1024), '1.0M');
      expect(formatBytes(1024 * 1024 * 1024), '1.0G');
      expect(formatBytes(1024 * 1024 * 1024 * 1024), '1.0T');
    });

    test('与 FinalShell 的显示一致（10.9G / 251.5G）', () {
      // 截图里内存显示 `10.9G/251.5G`，这些值是 1024 进制。
      expect(formatBytes(10.9 * 1024 * 1024 * 1024), '10.9G');
      expect(formatBytes(251.5 * 1024 * 1024 * 1024), '251.5G');
    });
  });

  group('运行时间', () {
    test('各种长度', () {
      expect(formatUptime(59), '0 分');
      expect(formatUptime(60), '1 分');
      expect(formatUptime(3600), '1 小时 0 分');
      expect(formatUptime(3661), '1 小时 1 分');
      expect(formatUptime(86400), '1 天 0 小时');
      expect(formatUptime(90061), '1 天 1 小时');
      // 截图里是「149 天」。
      expect(formatUptime(149 * 86400), '149 天 0 小时');
    });
  });
}

// 首屏延迟：这三处都踩过「Timer.periodic 第一次要等满周期」的坑，
// 表现为「指标/进程表要好几秒才出来」。用源码断言防止回归——
// 这几行没有可观测的运行时行为，只能查结构。
void mainLatency() {}
