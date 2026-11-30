// 把仓库根 build/ 里的 agent 构建收集到 app/assets/agent/，供打包进应用。
//
//   dart run tool/collect_agents.dart
//
// 目标文件名必须和 [AgentBootstrap] 约定的平台名一致：
//   fs-agent-linux-x64、fs-agent-linux-arm64、fs-agent-darwin-arm64 …
//
// 二进制不进版本库（见根 .gitignore）；发布前跑一次，或者交给 CI。
import 'dart:io';

import 'package:path/path.dart' as p;

void main() {
  final app = Directory.current.path;
  // 允许从仓库根或 app/ 运行。
  final root = Directory(p.join(app, 'packages', 'fs_agent')).existsSync()
      ? app
      : p.normalize(p.join(app, '..'));
  final build = Directory(p.join(root, 'build'));
  final assets = Directory(p.join(root, 'app', 'assets', 'agent'));

  if (!build.existsSync()) {
    stderr.writeln('找不到 ${build.path}；先构建 agent：');
    stderr.writeln('  cd packages/fs_agent && dart run tool/build_agent.dart '
        '-o ../../build/fs-agent-linux-x64');
    exit(1);
  }
  assets.createSync(recursive: true);

  var copied = 0;
  for (final file in build.listSync().whereType<File>()) {
    final name = p.basename(file.path);
    if (!name.startsWith('fs-agent-')) continue;
    final target = File(p.join(assets.path, name));
    file.copySync(target.path);
    stdout.writeln('${file.path} → ${target.path}');
    copied++;
  }

  // 本机 agent：本地终端要用。build_agent.dart 产出的是 fs-agent(.exe)，
  // 没有平台后缀，这里按当前平台改名收进来。
  final host = File(p.join(build.path, Platform.isWindows ? 'fs-agent.exe' : 'fs-agent'));
  if (host.existsSync()) {
    final target = File(p.join(assets.path, 'fs-agent-${_hostPlatform()}'));
    host.copySync(target.path);
    stdout.writeln('${host.path} → ${target.path}（本地终端）');
    copied++;
  }

  if (copied == 0) {
    stderr.writeln('${build.path} 里没有 fs-agent-<platform> 文件');
    exit(1);
  }
  stdout.writeln('完成：$copied 个构建');
}

/// 当前运行 [collect_agents] 的机器平台，和 [AgentBootstrap.platformOf] 一致。
String _hostPlatform() {
  final os = Platform.isWindows
      ? 'windows'
      : Platform.isMacOS
          ? 'darwin'
          : 'linux';
  String machine;
  if (Platform.isWindows) {
    machine = Platform.environment['PROCESSOR_ARCHITECTURE'] ?? 'x64';
  } else {
    machine = Process.runSync('uname', ['-m']).stdout.toString();
  }
  final lower = machine.toLowerCase();
  final arch = lower.contains('arm64') || lower.contains('aarch64')
      ? 'arm64'
      : 'x64';
  return '$os-$arch';
}