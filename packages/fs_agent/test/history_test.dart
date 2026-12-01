import 'package:fs_agent/src/history.dart';
import 'package:test/test.dart';

void main() {
  group('bash 历史', () {
    test('一行一条命令', () {
      expect(parseBashHistory('ls -la\ncd /tmp\ngit status\n'), [
        'ls -la',
        'cd /tmp',
        'git status',
      ]);
    });

    test('跳过 #<epoch> 时间戳行（有的机器配了 HISTTIMEFORMAT）', () {
      expect(
        parseBashHistory('#1700000000\nls -la\n#1700000060\ngit status\n'),
        ['ls -la', 'git status'],
      );
    });

    test('注释命令 # 123 不是时间戳（中间有空格）', () {
      expect(parseBashHistory('# 123\nls\n'), ['# 123', 'ls']);
    });

    test(r'行尾 \ 是明确的续行', () {
      expect(parseBashHistory('echo one \\\necho two\n'), ['echo one echo two']);
    });

    test('空行被跳过', () {
      expect(parseBashHistory('\n\nls\n\n'), ['ls']);
    });

    test('空文件得到空列表', () {
      expect(parseBashHistory(''), isEmpty);
    });
  });

  group('zsh 历史', () {
    test('扩展格式 : epoch:duration;command 只取命令', () {
      expect(
        parseZshHistory(': 1700000000:0;ls -la\n: 1700000060:5;git status\n'),
        ['ls -la', 'git status'],
      );
    });

    test(r'多行命令用 \n 转义还原', () {
      expect(parseZshHistory(r': 1700000000:0;echo a\n echo b'), [
        'echo a\n echo b',
      ]);
    });

    test('普通（非扩展）格式：一行一条', () {
      expect(parseZshHistory('ls\ncd /tmp\n'), ['ls', 'cd /tmp']);
    });

    test(r'行尾 \ 表示续行', () {
      expect(parseZshHistory('echo one \\\necho two\n'), ['echo one echo two']);
    });
  });

  group('fish 历史', () {
    test('- cmd 提取命令，when 跳过', () {
      expect(
        parseFishHistory(
          '- cmd: ls -la\n  when: 1700000000\n'
          '- cmd: git status\n  when: 1700000060\n',
        ),
        ['ls -la', 'git status'],
      );
    });

    test('多行命令的缩进续行', () {
      expect(parseFishHistory('- cmd: echo a\n  echo b\n  when: 1\n'), [
        'echo a\necho b',
      ]);
    });
  });

  group('按 shell 选历史文件', () {
    test('zsh 优先 .zsh_history，再退 .bash_history', () {
      final candidates = historyCandidates('/usr/bin/zsh');
      expect(candidates.map((c) => c.relative), [
        '.zsh_history',
        '.bash_history',
      ]);
      expect(candidates.first.shell, 'zsh');
    });

    test('fish 优先 fish_history', () {
      expect(
        historyCandidates('/usr/bin/fish').first.relative,
        '.local/share/fish/fish_history',
      );
    });

    test('未知 / 空 shell 默认按 bash', () {
      expect(historyCandidates(null).first.shell, 'bash');
      expect(historyCandidates('/bin/sh').first.relative, '.bash_history');
    });

    test('分派到对应解析器', () {
      expect(parseHistory('zsh', ': 1:0;ls\n'), ['ls']);
      expect(parseHistory('fish', '- cmd: ls\n'), ['ls']);
      expect(parseHistory('bash', 'ls\n'), ['ls']);
    });
  });
}
