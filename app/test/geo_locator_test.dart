import 'dart:io';
import 'dart:typed_data';

import 'package:fineshell/geo/geo_locator.dart';
import 'package:fineshell/geo/mmdb_reader.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('记录 → 文字', () {
    test('国家代码优先，服务标签在前也不影响', () {
      expect(describeRecord(['google', 'us']), '美国');
      expect(describeRecord(['us', 'google']), '美国');
    });

    test('内网优先于其他标签', () {
      expect(describeRecord(['private']), '内网');
      expect(describeRecord(['cn', 'private']), '内网');
    });

    test('只有服务标签时显示标签本身', () {
      expect(describeRecord(['google']), 'google');
    });

    test('字符串记录也能用，空与缺失返回 null', () {
      expect(describeRecord('cn'), '中国');
      expect(describeRecord(const <Object?>[]), isNull);
      expect(describeRecord(null), isNull);
    });

    test('表里没有的国家代码显示大写', () {
      expect(countryName('zz'), 'ZZ');
      expect(countryName('cn'), '中国');
    });
  });

  group('真实的 geoip.metadb（国家级）', () {
    late GeoLocator geo;

    setUpAll(() {
      final bytes = File('assets/geoip/geoip.metadb').readAsBytesSync();
      geo = GeoLocator(MmdbReader.open(Uint8List.fromList(bytes)));
    });

    test('中国大陆的 IP 显示中国', () {
      expect(geo.describe('114.114.114.114'), '中国');
      expect(geo.describe('39.72.92.235'), '中国');
      expect(geo.describe('223.166.20.253'), '中国');
    });

    test('海外的 IP 显示国家', () {
      expect(geo.describe('8.8.8.8'), '美国');
    });

    test('内网地址显示内网', () {
      expect(geo.describe('10.0.0.1'), '内网');
    });

    test('IPv6 也能查', () {
      expect(geo.describe('2001:4860:4860::8888'), '美国');
    });

    test('不是 IP 的字符串返回 null', () {
      expect(geo.describe('not-an-ip'), isNull);
    });
  });

  test('不是 MMDB 的内容抛出 FormatException', () {
    expect(
      () => MmdbReader.open(Uint8List.fromList(List.filled(64, 0))),
      throwsFormatException,
    );
  });
}
