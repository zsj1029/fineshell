/// IP 归属地（国家级）：查 `assets/geoip/geoip.metadb`（MetaCubeX / mihomo 的 MMDB）。
///
/// 这个库的记录是**国家代码与服务标签**（如 `cn`、`us`、`google`、`private`），
/// 没有省、市与运营商。界面上只能显示到国家。
library;

import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;

import 'mmdb_reader.dart';

class GeoLocator {
  GeoLocator(this._reader);

  final MmdbReader _reader;

  static const assetPath = 'assets/geoip/geoip.metadb';

  static Future<GeoLocator>? _loading;

  /// 载入一次，之后复用同一个实例。
  static Future<GeoLocator> load() => _loading ??= () async {
    final data = await rootBundle.load(assetPath);
    return GeoLocator(MmdbReader.open(data.buffer.asUint8List()));
  }();

  /// 一个 IP 的归属地文字，如 `中国`、`美国`、`内网`。无法解析或查不到时返回 null。
  String? describe(String ip) {
    final address = InternetAddress.tryParse(ip);
    if (address == null) return null;
    return describeRecord(_reader.lookup(address.rawAddress));
  }
}

final _countryCode = RegExp(r'^[a-z]{2}$');

/// 把库里的记录换成文字：内网优先；其次取第一个国家代码；都没有时取第一个标签。
String? describeRecord(Object? record) {
  final tags = switch (record) {
    List() => [
      for (final item in record)
        if (item is String) item,
    ],
    String() => [record],
    _ => const <String>[],
  };
  if (tags.isEmpty) return null;
  if (tags.contains('private')) return '内网';
  for (final tag in tags) {
    if (_countryCode.hasMatch(tag)) return countryName(tag);
  }
  return tags.first;
}

/// ISO 3166 两位代码（小写）→ 中文名。表里没有的显示大写代码。
String countryName(String code) => _countryNames[code] ?? code.toUpperCase();

const _countryNames = <String, String>{
  'cn': '中国',
  'hk': '中国香港',
  'mo': '中国澳门',
  'tw': '中国台湾',
  'us': '美国',
  'ca': '加拿大',
  'mx': '墨西哥',
  'br': '巴西',
  'ar': '阿根廷',
  'cl': '智利',
  'co': '哥伦比亚',
  'pe': '秘鲁',
  'gb': '英国',
  'ie': '爱尔兰',
  'fr': '法国',
  'de': '德国',
  'nl': '荷兰',
  'be': '比利时',
  'lu': '卢森堡',
  'ch': '瑞士',
  'at': '奥地利',
  'it': '意大利',
  'es': '西班牙',
  'pt': '葡萄牙',
  'se': '瑞典',
  'no': '挪威',
  'fi': '芬兰',
  'dk': '丹麦',
  'is': '冰岛',
  'pl': '波兰',
  'cz': '捷克',
  'sk': '斯洛伐克',
  'hu': '匈牙利',
  'ro': '罗马尼亚',
  'bg': '保加利亚',
  'gr': '希腊',
  'tr': '土耳其',
  'ua': '乌克兰',
  'ru': '俄罗斯',
  'by': '白俄罗斯',
  'lt': '立陶宛',
  'lv': '拉脱维亚',
  'ee': '爱沙尼亚',
  'il': '以色列',
  'ae': '阿联酋',
  'sa': '沙特阿拉伯',
  'ir': '伊朗',
  'in': '印度',
  'pk': '巴基斯坦',
  'bd': '孟加拉国',
  'th': '泰国',
  'vn': '越南',
  'my': '马来西亚',
  'sg': '新加坡',
  'id': '印度尼西亚',
  'ph': '菲律宾',
  'kr': '韩国',
  'jp': '日本',
  'au': '澳大利亚',
  'nz': '新西兰',
  'za': '南非',
  'eg': '埃及',
  'ng': '尼日利亚',
  'ke': '肯尼亚',
};
