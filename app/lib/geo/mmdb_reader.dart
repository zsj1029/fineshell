/// MaxMind DB（MMDB）只读解析：按 IP 查记录。
///
/// 只实现查询需要的部分：元数据、二叉搜索树、数据区的全部类型（指针、字符串、
/// 整数、map、array、布尔、浮点）。不做写入，不做缓存之外的优化。
/// 规范：https://maxmind.github.io/MaxMind-DB/
library;

import 'dart:convert';
import 'dart:typed_data';

class MmdbReader {
  MmdbReader._(this._bytes, this.metadata, this._dataStart)
    : nodeCount = metadata['node_count'] as int,
      recordSize = metadata['record_size'] as int,
      ipVersion = metadata['ip_version'] as int;

  final Uint8List _bytes;

  /// 元数据：`database_type`、`description`、`build_epoch` 等。
  final Map<String, Object?> metadata;

  final int nodeCount;
  final int recordSize;
  final int ipVersion;

  /// 数据区的起点（搜索树之后的 16 字节分隔符之后）。
  final int _dataStart;

  int get _nodeBytes => recordSize * 2 ~/ 8;

  /// 打开一个 MMDB 文件的内容。格式不对时抛 [FormatException]。
  factory MmdbReader.open(Uint8List bytes) {
    final marker = _findLastMarker(bytes);
    if (marker < 0) throw const FormatException('不是 MMDB 文件（缺少元数据标记）');
    final metaStart = marker + _marker.length;
    final meta = _Decoder(bytes).decodeAt(metaStart, metaStart).$1;
    if (meta is! Map<String, Object?>) {
      throw const FormatException('MMDB 元数据不是 map');
    }
    final nodeCount = meta['node_count'];
    final recordSize = meta['record_size'];
    if (nodeCount is! int || recordSize is! int) {
      throw const FormatException('MMDB 元数据缺少 node_count / record_size');
    }
    if (recordSize != 24 && recordSize != 28 && recordSize != 32) {
      throw FormatException('不支持的 record_size：$recordSize');
    }
    final treeSize = nodeCount * (recordSize * 2 ~/ 8);
    return MmdbReader._(bytes, meta, treeSize + 16);
  }

  /// 查 IP 对应的记录。`address` 是 4 字节（IPv4）或 16 字节（IPv6）。
  /// 找不到返回 null。
  Object? lookup(Uint8List address) {
    final List<int> bits;
    if (address.length == 4) {
      if (ipVersion == 6) {
        // IPv4 在 IPv6 库里放在 ::a.b.c.d：先走 96 个 0 位。
        bits = [...List.filled(96, 0), ..._bitsOf(address)];
      } else {
        bits = _bitsOf(address);
      }
    } else if (address.length == 16) {
      if (ipVersion != 6) return null;
      bits = _bitsOf(address);
    } else {
      throw ArgumentError('IP 地址必须是 4 或 16 字节');
    }

    var node = 0;
    for (final bit in bits) {
      if (node >= nodeCount) break;
      node = _record(node, bit);
    }
    if (node == nodeCount) return null; // 没有数据
    if (node < nodeCount) return null; // 位用完了还在树里，数据库异常
    // 记录值 = nodeCount + 16 + 数据区偏移；数据区在文件中从 _dataStart 开始。
    final offset = _dataStart + (node - nodeCount - 16);
    return _Decoder(_bytes).decodeAt(offset, _dataStart).$1;
  }

  /// 第 [node] 个节点里，由 [bit] 选出的那条记录的值。
  int _record(int node, int bit) {
    final base = node * _nodeBytes;
    final b = _bytes;
    switch (recordSize) {
      case 24:
        final o = base + bit * 3;
        return (b[o] << 16) | (b[o + 1] << 8) | b[o + 2];
      case 28:
        final mid = b[base + 3];
        if (bit == 0) {
          return ((mid >> 4) << 24) |
              (b[base] << 16) |
              (b[base + 1] << 8) |
              b[base + 2];
        }
        return ((mid & 0x0F) << 24) |
            (b[base + 4] << 16) |
            (b[base + 5] << 8) |
            b[base + 6];
      default: // 32
        final o = base + bit * 4;
        return (b[o] << 24) | (b[o + 1] << 16) | (b[o + 2] << 8) | b[o + 3];
    }
  }

  static List<int> _bitsOf(Uint8List address) => [
    for (final byte in address)
      for (var i = 7; i >= 0; i--) (byte >> i) & 1,
  ];

  static final List<int> _marker = [
    0xAB,
    0xCD,
    0xEF,
    ...'MaxMind.com'.codeUnits,
  ];

  /// 元数据标记在文件末尾附近，取最后一次出现。
  static int _findLastMarker(Uint8List bytes) {
    for (var i = bytes.length - _marker.length; i >= 0; i--) {
      var match = true;
      for (var j = 0; j < _marker.length; j++) {
        if (bytes[i + j] != _marker[j]) {
          match = false;
          break;
        }
      }
      if (match) return i;
    }
    return -1;
  }
}

/// 数据区解码。指针相对于 [base]（数据区或元数据区的起点）计算。
class _Decoder {
  _Decoder(this._b);

  final Uint8List _b;

  /// 从 [pos] 解码一个值。返回值与解码后的位置。
  (Object?, int) decodeAt(int pos, int base) {
    final ctrl = _b[pos];
    pos += 1;
    var type = ctrl >> 5;

    if (type == 1) {
      // 指针：SS 决定后面跟几个字节；指针指向的值本身才是结果，位置仍停在指针之后。
      final ss = (ctrl >> 3) & 0x3;
      final vvv = ctrl & 0x7;
      int pointer;
      switch (ss) {
        case 0:
          pointer = (vvv << 8) | _b[pos];
          pos += 1;
        case 1:
          pointer = ((vvv << 16) | (_b[pos] << 8) | _b[pos + 1]) + 2048;
          pos += 2;
        case 2:
          pointer =
              ((vvv << 24) |
                  (_b[pos] << 16) |
                  (_b[pos + 1] << 8) |
                  _b[pos + 2]) +
              526336;
          pos += 3;
        default:
          pointer = _uint(pos, 4);
          pos += 4;
      }
      final (value, _) = decodeAt(base + pointer, base);
      return (value, pos);
    }

    if (type == 0) {
      // 扩展类型：类型号 = 7 + 下一个字节。
      type = 7 + _b[pos];
      pos += 1;
    }

    var size = ctrl & 0x1F;
    if (size == 29) {
      size = 29 + _b[pos];
      pos += 1;
    } else if (size == 30) {
      size = 285 + _uint(pos, 2);
      pos += 2;
    } else if (size == 31) {
      size = 65821 + _uint(pos, 3);
      pos += 3;
    }

    switch (type) {
      case 2: // utf8 字符串
        return (utf8.decode(_b.sublist(pos, pos + size)), pos + size);
      case 3: // double
        final data = ByteData.sublistView(_b, pos, pos + 8);
        return (data.getFloat64(0), pos + 8);
      case 4: // bytes
        return (Uint8List.fromList(_b.sublist(pos, pos + size)), pos + size);
      case 5: // uint16
      case 6: // uint32
      case 9: // uint64
      case 10: // uint128（超过 int 范围时只保留低 64 位）
        return (_uint(pos, size), pos + size);
      case 7: // map
        final map = <String, Object?>{};
        var p = pos;
        for (var i = 0; i < size; i++) {
          final (key, afterKey) = decodeAt(p, base);
          final (value, afterValue) = decodeAt(afterKey, base);
          map[key as String] = value;
          p = afterValue;
        }
        return (map, p);
      case 8: // int32
        final raw = _uint(pos, size);
        final signed = size == 4 && raw >= 0x80000000 ? raw - 0x100000000 : raw;
        return (signed, pos + size);
      case 11: // array
        final list = <Object?>[];
        var p = pos;
        for (var i = 0; i < size; i++) {
          final (value, next) = decodeAt(p, base);
          list.add(value);
          p = next;
        }
        return (list, p);
      case 14: // boolean：值在 size 里，没有负载
        return (size != 0, pos);
      case 15: // float
        final data = ByteData.sublistView(_b, pos, pos + 4);
        return (data.getFloat32(0), pos + 4);
      default:
        throw FormatException('MMDB 不支持的数据类型：$type');
    }
  }

  int _uint(int pos, int size) {
    var value = 0;
    for (var i = 0; i < size; i++) {
      value = (value << 8) | _b[pos + i];
    }
    return value;
  }
}
