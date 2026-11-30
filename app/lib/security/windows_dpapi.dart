/// Windows 的 DPAPI：在当前用户范围内加密/解密数据，进程内调用（不启动
/// PowerShell）。移植自 BaoCode `lib/models/windows_dpapi.dart`（见 VENDOR.md）。
///
/// 加密后的数据只有同一个 Windows 用户能解开；拷到别的机器或别的用户下
/// 会解密失败——这正是「密码加密存本机」想要的性质。
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'secret_store.dart' show SecretStoreException;

/// [data] 用当前用户的范围加密。
Uint8List dpapiProtect(Uint8List data) => _crypt(data, protect: true);

/// 解开 [dpapiProtect] 的结果。
Uint8List dpapiUnprotect(Uint8List data) => _crypt(data, protect: false);

Uint8List _crypt(Uint8List data, {required bool protect}) {
  final input = _alloc<_Blob>(sizeOf<_Blob>());
  final output = _alloc<_Blob>(sizeOf<_Blob>());
  // LocalAlloc(0) 可能返回空指针，至少分配一个字节。
  final bytes = _alloc<Uint8>(data.isEmpty ? 1 : data.length);
  try {
    bytes.asTypedList(data.length).setAll(0, data);
    input.ref
      ..cbData = data.length
      ..pbData = bytes;
    final ok = (protect ? _cryptProtectData : _cryptUnprotectData)(
      input,
      nullptr,
      nullptr,
      nullptr,
      nullptr,
      _cryptProtectUiForbidden,
      output,
    );
    if (ok == 0) {
      final error = _getLastError();
      throw SecretStoreException(
        'Windows 无法${protect ? '加密' : '解密'}（错误码 $error）',
      );
    }
    final result = output.ref.pbData;
    try {
      return Uint8List.fromList(result.asTypedList(output.ref.cbData));
    } finally {
      _localFree(result.cast());
    }
  } finally {
    // 不要把手里的明文留在已释放的内存里。
    bytes.asTypedList(data.length).fillRange(0, data.length, 0);
    _localFree(bytes.cast());
    _localFree(input.cast());
    _localFree(output.cast());
  }
}

Pointer<T> _alloc<T extends NativeType>(int bytes) {
  final pointer = _localAlloc(_lmemZeroInit, bytes);
  if (pointer == nullptr) throw StateError('内存不足');
  return pointer.cast();
}

/// `DATA_BLOB`。
final class _Blob extends Struct {
  @Uint32()
  external int cbData;

  external Pointer<Uint8> pbData;
}

const _cryptProtectUiForbidden = 0x1;
const _lmemZeroInit = 0x40;

final _crypt32 = DynamicLibrary.open('crypt32.dll');
final _kernel32 = DynamicLibrary.open('kernel32.dll');

typedef _CryptNative = Int32 Function(
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  Uint32,
  Pointer<_Blob>,
);
typedef _CryptDart = int Function(
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<_Blob>,
  Pointer<Void>,
  Pointer<Void>,
  int,
  Pointer<_Blob>,
);

// 叶子调用：保证中间不跑 VM 的代码，GetLastError 才拿得到。
final _cryptProtectData = _crypt32.lookupFunction<_CryptNative, _CryptDart>(
  'CryptProtectData',
  isLeaf: true,
);

final _cryptUnprotectData = _crypt32.lookupFunction<_CryptNative, _CryptDart>(
  'CryptUnprotectData',
  isLeaf: true,
);

final _getLastError = _kernel32
    .lookupFunction<Uint32 Function(), int Function()>(
      'GetLastError',
      isLeaf: true,
    );

final _localAlloc = _kernel32
    .lookupFunction<
      Pointer<Void> Function(Uint32, IntPtr),
      Pointer<Void> Function(int, int)
    >('LocalAlloc');

final _localFree = _kernel32
    .lookupFunction<
      Pointer<Void> Function(Pointer<Void>),
      Pointer<Void> Function(Pointer<Void>)
    >('LocalFree');
