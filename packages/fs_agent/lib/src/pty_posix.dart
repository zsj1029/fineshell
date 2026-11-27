/// POSIX：`posix_openpt` + `posix_spawn`，只用 libc。
///
/// 为什么不用 `Process.start`：Dart 的 `Process` 不能把子进程接到一个伪终端
/// 上，而交互式 shell 和 TUI 程序需要终端（isatty、行规程、SIGWINCH、窗口
/// 大小）。为什么不在 Dart 里 fork：fork 之后只有调用线程继续，Dart 运行时
/// 不能在那里跑；`posix_spawn` 把这部分留在 libc 里，Dart 侧只做 FFI 调用。
///
/// 这里**有意不用 build hook 编原生库**：全部通过 `DynamicLibrary.process()`
/// 调 libc 已有的符号，这样 agent 能直接 `dart compile exe` 成单文件，
/// 远端不需要编译工具链，也不需要额外分发 `.so`。
///
/// 阻塞调用（读 master、等子进程退出）放在一个辅助 isolate 里，主 isolate
/// 的事件循环不会被卡住。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'pty.dart';

final class PosixPty implements Pty {
  PosixPty._({
    required this.pid,
    required int master,
    required ReceivePort receive,
    required Pointer<Int64> allowance,
  }) : _master = master,
       _receive = receive,
       _allowance = allowance {
    _receive.listen((message) {
      switch (message) {
        case TransferableTypedData data:
          _output.add(data.materialize().asUint8List());
        case int code:
          _exitCode.complete(code);
          _closeMaster();
          unawaited(_output.close());
          _receive.close();
          _libc.free(_allowance.cast());
      }
    });
  }

  static Future<Pty> start(PtyLaunch launch) async {
    final libc = _libc;
    final path = _resolve(launch.executable, launch.environment);
    if (path == null) {
      throw PtyException('找不到可执行文件：${launch.executable}');
    }
    final arena = _Arena();
    var master = -1;
    try {
      master = libc.posixOpenpt(_Constants.oRdwr | _Constants.oNoctty);
      if (master < 0) {
        throw PtyException('posix_openpt 失败', detail: 'errno ${libc.errno}');
      }
      if (libc.grantpt(master) != 0 || libc.unlockpt(master) != 0) {
        throw PtyException(
          'grantpt/unlockpt 失败',
          detail: 'errno ${libc.errno}',
        );
      }
      final namePointer = libc.ptsname(master);
      if (namePointer == nullptr) {
        throw PtyException('ptsname 失败', detail: 'errno ${libc.errno}');
      }
      final slavePath = _readCString(namePointer);
      _setWindowSize(master, launch.columns, launch.rows);

      final actions = arena.allocate(512);
      final attributes = arena.allocate(1024);
      libc.fileActionsInit(actions);
      libc.spawnattrInit(attributes);

      // 在子进程里：先 setsid 成为新会话的首进程，再打开从端——Linux 会把
      // 它设成这个会话的控制终端。master 在子进程里必须关掉，否则子进程
      // 自己也占着终端的一端，永远不会读到 EIO。
      libc.fileActionsAddclose(actions, master);
      libc.fileActionsAddopen(
        actions,
        0,
        arena.string(slavePath),
        _Constants.oRdwr,
        0,
      );
      libc.fileActionsAdddup2(actions, 0, 1);
      libc.fileActionsAdddup2(actions, 0, 2);

      var program = path;
      var argv = [path, ...launch.arguments];
      final addChdir = libc.fileActionsAddchdir;
      if (addChdir != null) {
        addChdir(actions, arena.string(launch.workingDirectory));
      } else {
        // 老 glibc 没有 posix_spawn_file_actions_addchdir_np：让 sh 先 cd
        // 再 exec 成目标程序，用 "$@" 避免自己拼引号。
        program = '/bin/sh';
        argv = [
          '/bin/sh',
          '-c',
          r'cd "$0" && exec "$@"',
          launch.workingDirectory,
          path,
          ...launch.arguments,
        ];
      }

      // 子进程要有干净的信号状态：agent 的 VM 屏蔽并忽略了一些信号，
      // 若继承下去，交互式程序会表现异常。
      final mask = arena.allocate(256);
      libc.sigemptyset(mask);
      libc.spawnattrSetsigmask(attributes, mask);
      final defaults = arena.allocate(256);
      libc.sigfillset(defaults);
      libc.spawnattrSetsigdefault(attributes, defaults);
      libc.spawnattrSetflags(
        attributes,
        _Constants.spawnSetsid |
            _Constants.spawnSetsigmask |
            _Constants.spawnSetsigdef,
      );

      final environment = launch.environment ?? Platform.environment;
      final pidPointer = arena.allocate(8).cast<Int32>();
      final result = libc.posixSpawn(
        pidPointer,
        arena.string(program),
        actions,
        attributes,
        arena.strings(argv),
        arena.strings([
          for (final MapEntry(:key, :value) in environment.entries)
            '$key=$value',
        ]),
      );
      libc.fileActionsDestroy(actions);
      libc.spawnattrDestroy(attributes);
      if (result != 0) {
        throw PtyException(
          '${launch.executable} 启动失败',
          detail: 'posix_spawn 返回 $result',
        );
      }
      final pid = pidPointer.value;

      // macOS 在从端第一次被打开之前记不住窗口大小，这里再设一次。
      if (Platform.isMacOS) {
        _setWindowSize(master, launch.columns, launch.rows);
      }

      // 流控：allowed 是「总共允许多少字节」，consumed 由辅助 isolate 累加。
      // 第一次调用 allow(n) 之前不限量。
      final allowance = libc.malloc(16).cast<Int64>();
      allowance[0] = _unlimited;
      allowance[1] = 0;

      final receive = ReceivePort();
      await Isolate.spawn(_watchTerminal, (
        receive.sendPort,
        master,
        pid,
        allowance.address,
      ));
      return PosixPty._(
        pid: pid,
        master: master,
        receive: receive,
        allowance: allowance,
      );
    } on Object {
      if (master >= 0) libc.close(master);
      rethrow;
    } finally {
      arena.release();
    }
  }

  @override
  final int pid;

  final ReceivePort _receive;
  final Pointer<Int64> _allowance;

  int _master;
  final StreamController<Uint8List> _output = StreamController();
  final Completer<int> _exitCode = Completer();
  bool _paused = false;

  static const _unlimited = 0x7fffffffffffffff;

  @override
  Stream<Uint8List> get output => _output.stream;

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  void write(Uint8List data) {
    if (_master < 0 || data.isEmpty) return;
    final libc = _libc;
    final buffer = libc.malloc(data.length).cast<Uint8>();
    try {
      buffer.asTypedList(data.length).setAll(0, data);
      var written = 0;
      while (written < data.length) {
        final count = libc.write(
          _master,
          (buffer + written).cast(),
          data.length - written,
        );
        if (count < 0) {
          final errno = libc.errno;
          if (errno == _Constants.eintr) continue;
          if (errno == _Constants.eagain) {
            sleep(const Duration(milliseconds: 1));
            continue;
          }
          return;
        }
        written += count;
      }
    } finally {
      libc.free(buffer.cast());
    }
  }

  @override
  void resize(int columns, int rows) {
    if (_master >= 0) _setWindowSize(_master, columns, rows);
  }

  @override
  void pause() {
    // 把允许量停在已读的位置：辅助 isolate 读到这个边界就等。
    if (_paused || _exitCode.isCompleted) return;
    _paused = true;
    _allowance[0] = _allowance[1];
  }

  @override
  void resume() {
    if (!_paused || _exitCode.isCompleted) return;
    _paused = false;
    _allowance[0] = _unlimited;
  }

  @override
  void kill([int signal = 1]) {
    if (_exitCode.isCompleted) return;
    // 继续读，才能看到它真的结束（子进程的最后一句话也得读出来）。
    _allowance[0] = _unlimited;
    final libc = _libc;
    // 先整组（shell 和它的作业），再是进程自己。
    libc.kill(-pid, signal);
    libc.kill(pid, signal);
  }

  void _closeMaster() {
    if (_master < 0) return;
    _libc.close(_master);
    _master = -1;
  }

  static void _setWindowSize(int master, int columns, int rows) {
    final libc = _libc;
    final size = libc.malloc(8).cast<Uint16>();
    try {
      size[0] = rows.clamp(1, 0xffff);
      size[1] = columns.clamp(1, 0xffff);
      size[2] = 0;
      size[3] = 0;
      libc.ioctl(master, _Constants.tiocswinsz, size.cast());
    } finally {
      libc.free(size.cast());
    }
  }

  static String? _resolve(String executable, Map<String, String>? environment) {
    if (executable.contains('/')) {
      return File(executable).existsSync() ? executable : null;
    }
    final path = (environment ?? Platform.environment)['PATH'] ?? '';
    for (final dir in path.split(':')) {
      if (dir.isEmpty) continue;
      final candidate = '$dir/$executable';
      final stat = FileStat.statSync(candidate);
      if (stat.type == FileSystemEntityType.file && stat.mode & 0x49 != 0) {
        return candidate;
      }
    }
    return null;
  }

  static String _readCString(Pointer<Uint8> pointer) {
    var length = 0;
    while (pointer[length] != 0) {
      length++;
    }
    return String.fromCharCodes(pointer.asTypedList(length));
  }
}

/// 辅助 isolate：读终端输出直到 EIO，然后收割子进程拿退出码。
void _watchTerminal((SendPort, int, int, int) arguments) {
  final (port, master, pid, allowanceAddress) = arguments;
  final allowance = Pointer<Int64>.fromAddress(allowanceAddress);
  final libc = _libc;
  const bufferSize = 64 * 1024;
  final buffer = libc.malloc(bufferSize).cast<Uint8>();
  try {
    while (true) {
      // 被 pause 住时 room <= 0，等它被放开。
      var room = allowance[0] - allowance[1];
      while (room <= 0) {
        sleep(const Duration(milliseconds: 5));
        room = allowance[0] - allowance[1];
      }
      final request = room < bufferSize ? room : bufferSize;
      final count = libc.read(master, buffer.cast(), request);
      if (count > 0) {
        allowance[1] += count;
        port.send(
          TransferableTypedData.fromList([
            Uint8List.fromList(buffer.asTypedList(count)),
          ]),
        );
        continue;
      }
      if (count < 0 && libc.errno == _Constants.eintr) continue;
      // EIO：所有持有从端一方的进程都没了。
      break;
    }
  } finally {
    libc.free(buffer.cast());
  }

  final status = libc.malloc(4).cast<Int32>();
  var code = 0;
  try {
    while (libc.waitpid(pid, status, 0) < 0) {
      if (libc.errno != _Constants.eintr) break;
    }
    final value = status.value;
    final signal = value & 0x7f;
    code = signal == 0 ? (value >> 8) & 0xff : 128 + signal;
  } finally {
    libc.free(status.cast());
  }
  port.send(code);
}

/// 一次调用里的原生内存，最后一起释放。
class _Arena {
  final List<Pointer<Void>> _pointers = [];

  Pointer<Void> allocate(int size) {
    final pointer = _libc.malloc(size);
    final bytes = pointer.cast<Uint8>();
    for (var i = 0; i < size; i++) {
      bytes[i] = 0;
    }
    _pointers.add(pointer);
    return pointer;
  }

  Pointer<Uint8> string(String value) {
    final bytes = [...utf8.encode(value), 0];
    final pointer = allocate(bytes.length).cast<Uint8>();
    pointer.asTypedList(bytes.length).setAll(0, bytes);
    return pointer;
  }

  Pointer<Pointer<Uint8>> strings(List<String> values) {
    final array = allocate((values.length + 1) * 8).cast<Pointer<Uint8>>();
    for (var i = 0; i < values.length; i++) {
      array[i] = string(values[i]);
    }
    array[values.length] = nullptr;
    return array;
  }

  void release() {
    for (final pointer in _pointers) {
      _libc.free(pointer);
    }
    _pointers.clear();
  }
}

/// 常量。Linux 与 macOS 的取值不同，按平台选。
abstract final class _Constants {
  static final bool _mac = Platform.isMacOS;

  static const oRdwr = 2;
  static final oNoctty = _mac ? 0x20000 : 0x100;
  static final tiocswinsz = _mac ? 0x80087467 : 0x5414;

  static const spawnSetsigdef = 0x04;
  static const spawnSetsigmask = 0x08;
  static final spawnSetsid = _mac ? 0x0400 : 0x80;

  static const eintr = 4;
  static final eagain = _mac ? 35 : 11;
}

typedef _IntFromInt = int Function(int);

/// libc 的符号，从进程自身解析（Dart VM 已经链接了 libc）。
final class _Libc {
  _Libc._(DynamicLibrary lib)
    : posixOpenpt = lib.lookupFunction<Int32 Function(Int32), _IntFromInt>(
        'posix_openpt',
      ),
      grantpt = lib.lookupFunction<Int32 Function(Int32), _IntFromInt>(
        'grantpt',
      ),
      unlockpt = lib.lookupFunction<Int32 Function(Int32), _IntFromInt>(
        'unlockpt',
      ),
      ptsname = lib
          .lookupFunction<
            Pointer<Uint8> Function(Int32),
            Pointer<Uint8> Function(int)
          >('ptsname'),
      fileActionsInit = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('posix_spawn_file_actions_init'),
      fileActionsDestroy = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('posix_spawn_file_actions_destroy'),
      fileActionsAddopen = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Pointer<Uint8>, Int32, Uint32),
            int Function(Pointer<Void>, int, Pointer<Uint8>, int, int)
          >('posix_spawn_file_actions_addopen'),
      fileActionsAdddup2 = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32, Int32),
            int Function(Pointer<Void>, int, int)
          >('posix_spawn_file_actions_adddup2'),
      fileActionsAddclose = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int32),
            int Function(Pointer<Void>, int)
          >('posix_spawn_file_actions_addclose'),
      fileActionsAddchdir =
          lib.providesSymbol('posix_spawn_file_actions_addchdir_np')
          ? lib.lookupFunction<
              Int32 Function(Pointer<Void>, Pointer<Uint8>),
              int Function(Pointer<Void>, Pointer<Uint8>)
            >('posix_spawn_file_actions_addchdir_np')
          : null,
      spawnattrInit = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('posix_spawnattr_init'),
      spawnattrDestroy = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('posix_spawnattr_destroy'),
      spawnattrSetflags = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Int16),
            int Function(Pointer<Void>, int)
          >('posix_spawnattr_setflags'),
      spawnattrSetsigmask = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Void>)
          >('posix_spawnattr_setsigmask'),
      spawnattrSetsigdefault = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>, Pointer<Void>),
            int Function(Pointer<Void>, Pointer<Void>)
          >('posix_spawnattr_setsigdefault'),
      sigemptyset = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('sigemptyset'),
      sigfillset = lib
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('sigfillset'),
      posixSpawn = lib
          .lookupFunction<
            Int32 Function(
              Pointer<Int32>,
              Pointer<Uint8>,
              Pointer<Void>,
              Pointer<Void>,
              Pointer<Pointer<Uint8>>,
              Pointer<Pointer<Uint8>>,
            ),
            int Function(
              Pointer<Int32>,
              Pointer<Uint8>,
              Pointer<Void>,
              Pointer<Void>,
              Pointer<Pointer<Uint8>>,
              Pointer<Pointer<Uint8>>,
            )
          >('posix_spawn'),
      read = lib
          .lookupFunction<
            IntPtr Function(Int32, Pointer<Void>, IntPtr),
            int Function(int, Pointer<Void>, int)
          >('read'),
      write = lib
          .lookupFunction<
            IntPtr Function(Int32, Pointer<Void>, IntPtr),
            int Function(int, Pointer<Void>, int)
          >('write'),
      close = lib.lookupFunction<Int32 Function(Int32), _IntFromInt>('close'),
      ioctl = lib
          .lookupFunction<
            // 变参：Apple arm64 把第三个参数放在栈上。
            Int32 Function(Int32, UnsignedLong, VarArgs<(Pointer<Void>,)>),
            int Function(int, int, Pointer<Void>)
          >('ioctl'),
      kill = lib
          .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
            'kill',
          ),
      waitpid = lib
          .lookupFunction<
            Int32 Function(Int32, Pointer<Int32>, Int32),
            int Function(int, Pointer<Int32>, int)
          >('waitpid'),
      malloc = lib
          .lookupFunction<
            Pointer<Void> Function(IntPtr),
            Pointer<Void> Function(int)
          >('malloc'),
      free = lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('free'),
      _errnoLocation = lib
          .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
            Platform.isMacOS ? '__error' : '__errno_location',
          );

  static final _Libc instance = _Libc._(DynamicLibrary.process());

  final int Function(int) posixOpenpt;
  final int Function(int) grantpt;
  final int Function(int) unlockpt;
  final Pointer<Uint8> Function(int) ptsname;
  final int Function(Pointer<Void>) fileActionsInit;
  final int Function(Pointer<Void>) fileActionsDestroy;
  final int Function(Pointer<Void>, int, Pointer<Uint8>, int, int)
  fileActionsAddopen;
  final int Function(Pointer<Void>, int, int) fileActionsAdddup2;
  final int Function(Pointer<Void>, int) fileActionsAddclose;
  final int Function(Pointer<Void>, Pointer<Uint8>)? fileActionsAddchdir;
  final int Function(Pointer<Void>) spawnattrInit;
  final int Function(Pointer<Void>) spawnattrDestroy;
  final int Function(Pointer<Void>, int) spawnattrSetflags;
  final int Function(Pointer<Void>, Pointer<Void>) spawnattrSetsigmask;
  final int Function(Pointer<Void>, Pointer<Void>) spawnattrSetsigdefault;
  final int Function(Pointer<Void>) sigemptyset;
  final int Function(Pointer<Void>) sigfillset;
  final int Function(
    Pointer<Int32>,
    Pointer<Uint8>,
    Pointer<Void>,
    Pointer<Void>,
    Pointer<Pointer<Uint8>>,
    Pointer<Pointer<Uint8>>,
  )
  posixSpawn;
  final int Function(int, Pointer<Void>, int) read;
  final int Function(int, Pointer<Void>, int) write;
  final int Function(int) close;
  final int Function(int, int, Pointer<Void>) ioctl;
  final int Function(int, int) kill;
  final int Function(int, Pointer<Int32>, int) waitpid;
  final Pointer<Void> Function(int) malloc;
  final void Function(Pointer<Void>) free;
  final Pointer<Int32> Function() _errnoLocation;

  int get errno => _errnoLocation().value;
}

final _libc = _Libc.instance;
