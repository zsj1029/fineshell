// 把 agent 编成单文件可执行程序，放到仓库根的 build/。
//
//   cd packages/fs_agent
//   dart run tool/build_agent.dart              # → <仓库根>/build/fs-agent[.exe]
//   dart run tool/build_agent.dart -o <路径>
//
// agent 的目标形态就是这样：一个不依赖 Dart SDK、不依赖任何原生库的
// 二进制，scp 上去就能跑。
import 'dart:io';

Future<void> main(List<String> args) async {
  final root = Directory.current.path;
  final out = _outputPath(args, root);
  final target = File(out);
  target.parent.createSync(recursive: true);

  stdout.writeln('编译 fs_agent → $out');
  final result = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'exe',
    'bin/agent.dart',
    '-o',
    out,
  ], workingDirectory: root);
  if (result.exitCode != 0) {
    stderr
      ..writeln(result.stdout)
      ..writeln(result.stderr);
    exit(result.exitCode);
  }
  final size = target.lengthSync();
  stdout.writeln('完成：${(size / (1 << 20)).toStringAsFixed(1)} MB');
}

String _outputPath(List<String> args, String root) {
  final index = args.indexOf('-o');
  if (index >= 0 && index + 1 < args.length) return args[index + 1];
  final name = Platform.isWindows ? 'fs-agent.exe' : 'fs-agent';
  return '$root/../../build/$name';
}
