/// ssh 的密码/口令问答：脚本、轮询、取消。
///
/// 这里真的把 askpass 脚本跑起来（Windows 上是 cmd + PowerShell），
/// 验证它和应用之间的文件协议，而不是只测 Dart 侧。
library;

import 'dart:convert';
import 'dart:io';

import 'package:fineshell/session/ssh_askpass.dart';
import 'package:flutter_test/flutter_test.dart';

/// 像 ssh 那样运行 askpass 脚本。
Future<Process> _runScript(AskpassRun run, String prompt) {
  final script = run.environment['SSH_ASKPASS']!;
  if (Platform.isWindows) {
    return Process.start('cmd', [
      '/c',
      script,
      prompt,
    ], environment: run.environment);
  }
  return Process.start(script, [prompt], environment: run.environment);
}

void main() {
  test('OpenSSH 8.4 起支持 SSH_ASKPASS_REQUIRE=force', () {
    expect(
      SshAskpass.takesForcedAskpass('OpenSSH_for_Windows_9.5p2, LibreSSL'),
      isTrue,
    );
    expect(SshAskpass.takesForcedAskpass('OpenSSH_8.4p1, OpenSSL'), isTrue);
    expect(SshAskpass.takesForcedAskpass('OpenSSH_8.3p1, OpenSSL'), isFalse);
    expect(SshAskpass.takesForcedAskpass('OpenSSH_7.7p1, OpenSSL'), isFalse);
    expect(SshAskpass.takesForcedAskpass('something else'), isFalse);
  });

  test('提示交给 prompter，答案写回脚本的 stdout', () async {
    final askpass = SshAskpass(pollInterval: const Duration(milliseconds: 20));
    addTearDown(askpass.dispose);
    SshPrompt? asked;
    final run = await askpass.start((prompt) async {
      asked = prompt;
      return 's3cret';
    });
    addTearDown(run.close);

    final process = await _runScript(run, 'password:');
    final output = await process.stdout.transform(utf8.decoder).join();
    final code = await process.exitCode;

    expect(code, 0, reason: '脚本应当把答案交给 ssh');
    expect(output, 's3cret\n');
    expect(asked?.text, 'password:');
    expect(asked?.retry, isFalse);
    expect(run.prompted, isTrue);
    expect(run.cancelled, isFalse);
  });

  test('同一个会话里相同提示只问一次', () async {
    final askpass = SshAskpass(pollInterval: const Duration(milliseconds: 20));
    addTearDown(askpass.dispose);

    var asked = 0;
    final first = await askpass.start((prompt) async {
      asked++;
      return 's3cret';
    });
    addTearDown(first.close);
    final firstProcess = await _runScript(first, 'password:');
    expect(
      await firstProcess.stdout.transform(utf8.decoder).join(),
      's3cret\n',
    );
    expect(await firstProcess.exitCode, 0);

    // 模拟重连：新的 ssh 运行，提示文本相同。不该再问用户。
    final second = await askpass.start((prompt) async {
      fail('同一个提示不该再问：${prompt.text}');
    });
    addTearDown(second.close);
    final secondProcess = await _runScript(second, 'password:');
    expect(
      await secondProcess.stdout.transform(utf8.decoder).join(),
      's3cret\n',
    );
    expect(await secondProcess.exitCode, 0);
    expect(asked, 1);
  });

  test('答案被拒（retry）时重新问，并换成新答案', () async {
    final askpass = SshAskpass(pollInterval: const Duration(milliseconds: 20));
    addTearDown(askpass.dispose);

    final answers = <String>['wrong', 'right'];
    final retries = <bool>[];
    final run = await askpass.start((prompt) async {
      retries.add(prompt.retry);
      return answers.removeAt(0);
    });
    addTearDown(run.close);

    final first = await _runScript(run, 'password:');
    expect(await first.stdout.transform(utf8.decoder).join(), 'wrong\n');
    expect(await first.exitCode, 0);

    final second = await _runScript(run, 'password:');
    expect(await second.stdout.transform(utf8.decoder).join(), 'right\n');
    expect(await second.exitCode, 0);
    expect(retries, [false, true]);

    // 新答案也进缓存：下一次运行直接复用。
    final again = await askpass.start((prompt) async {
      fail('被拒后换上的答案应当被记住');
    });
    addTearDown(again.close);
    final third = await _runScript(again, 'password:');
    expect(await third.stdout.transform(utf8.decoder).join(), 'right\n');
    expect(await third.exitCode, 0);
  });

  test('forget 之后重新问（密码被拒的场景）', () async {
    final askpass = SshAskpass(pollInterval: const Duration(milliseconds: 20));
    addTearDown(askpass.dispose);

    var asked = 0;
    Future<String?> prompt(SshPrompt prompt) async {
      asked++;
      return 's3cret';
    }

    final first = await askpass.start(prompt);
    addTearDown(first.close);
    final firstProcess = await _runScript(first, 'password:');
    await firstProcess.stdout.drain<void>();
    expect(await firstProcess.exitCode, 0);
    expect(asked, 1);

    askpass.forget();

    final second = await askpass.start(prompt);
    addTearDown(second.close);
    final secondProcess = await _runScript(second, 'password:');
    await secondProcess.stdout.drain<void>();
    expect(await secondProcess.exitCode, 0);
    expect(asked, 2, reason: 'forget 之后必须重新问');
  });

  test('用户取消：脚本以非零退出，运行标记为取消', () async {
    final askpass = SshAskpass(pollInterval: const Duration(milliseconds: 20));
    addTearDown(askpass.dispose);
    var cancelled = false;
    final run = await askpass.start((prompt) async => null);
    run.onCancelled = () => cancelled = true;
    addTearDown(run.close);

    final process = await _runScript(run, 'password:');
    await process.stdout.drain<void>();
    final code = await process.exitCode;

    expect(code, isNot(0));
    expect(run.cancelled, isTrue);
    // onCancelled 在写回答案之后调用，给它一个调度机会。
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cancelled, isTrue, reason: '取消要通知调用方结束 ssh');
  });

  test('主机密钥提问不问用户，直接回答 no', () async {
    final askpass = SshAskpass(pollInterval: const Duration(milliseconds: 20));
    addTearDown(askpass.dispose);
    final run = await askpass.start((prompt) async {
      fail('主机密钥不该交给用户');
    });
    addTearDown(run.close);

    final process = await _runScript(run, 'continue connecting');
    final output = await process.stdout.transform(utf8.decoder).join();
    final code = await process.exitCode;

    expect(code, 0);
    expect(output, 'no\n');
    expect(run.prompted, isFalse, reason: '主机密钥不算登录提问');
  });
}
