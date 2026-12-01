import 'package:fineshell/terminal/command_bar.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<List<String>> pump(WidgetTester tester) async {
    final sent = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: CommandBar(onSubmit: sent.add)),
      ),
    );
    return sent;
  }

  testWidgets('回车发送一整行，末尾带回车', (tester) async {
    final sent = await pump(tester);
    await tester.enterText(find.byType(TextField), 'ls -la');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(sent, ['ls -la\r']);
  });

  testWidgets('↑ 能翻到**远端**历史（回归：历史按钮曾经永远是空的）', (tester) async {
    // 用户大多在终端里直接敲命令，那些不经过这个输入栏。只靠本栏的记录，
    // 历史永远是空的——必须从主机读。
    var loaded = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CommandBar(
            onSubmit: (_) {},
            loadHistory: () async {
              loaded++;
              return ['docker ps', 'git status'];
            },
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();

    // 第一次按 ↑：触发拉取，但这一下翻的是本栏（此刻为空）。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(loaded, 1, reason: '按 ↑ 应该去远端拉历史');

    // 远端历史到了之后，再按 ↑ 就能翻到。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'git status',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'docker ps',
    );
  });

  testWidgets('本栏输入的命令覆盖远端里的同名项（不重复）', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CommandBar(
            onSubmit: (_) {},
            loadHistory: () async => ['ls', 'pwd'],
          ),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    // 本栏输入 ls 再提交。
    await tester.enterText(find.byType(TextField), 'ls');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    // ↑ 上一条应该是最新的 ls（本栏的），再上一条是 pwd（远端），
    // 不会出现两个 ls。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'ls',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'pwd',
    );
  });

  testWidgets('历史面板：行高紧凑、宽度用满、长命令不被截断', (tester) async {
    // 用大一点的屏幕，才能看出「宽度用满」而不是贴左边一条。
    tester.view.physicalSize = const Size(1600, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: CommandBar(
              onSubmit: (_) {},
              loadHistory: () async => [
                'crontab -l',
                // 一条很长的命令，必须能完整看到，不能省略成 `…`。
                'docker images --format "{{.Repository}}:{{.Tag}}" | '
                    'grep quay.io | xargs -I{} docker pull {}',
              ],
            ),
          ),
        ),
      ),
    );

    // 打开历史面板。
    await tester.tap(find.text('历史'));
    await tester.pumpAndSettle();

    final longText = find.textContaining('docker images --format');
    expect(longText, findsOneWidget);
    final text = tester.widget<Text>(longText);
    // 不省略：overflow 不是 ellipsis（否则长命令会被截成 `…`）。
    expect(text.overflow, isNot(TextOverflow.ellipsis));
    expect(text.softWrap, isFalse);

    // 行高 22（默认菜单是 48）。
    final row = find.ancestor(
      of: longText,
      matching: find.byType(Container),
    );
    final first = tester.widget<Container>(row.first);
    expect(first.constraints?.maxHeight ?? 22, lessThanOrEqualTo(22));

    // 面板宽度用满了屏幕（>= 屏幕宽 - 32），不是按内容收缩。
    final panel = find.text('crontab -l');
    expect(panel, findsOneWidget);
    final panelSize = tester.getSize(
      find.ancestor(of: panel, matching: find.byType(ClipRRect)).first,
    );
    expect(panelSize.width, greaterThan(1400));
  });

  testWidgets('空行回车只发送换行', (tester) async {
    final sent = await pump(tester);
    await tester.tap(find.byType(TextField));
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(sent, ['\r']);
  });

  testWidgets('↑ 翻回历史，↓ 回到正在编辑的内容', (tester) async {
    final sent = await pump(tester);
    for (final cmd in ['pwd', 'whoami']) {
      await tester.enterText(find.byType(TextField), cmd);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
    }
    await tester.enterText(find.byType(TextField), 'draft');
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'whoami',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'pwd',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'whoami',
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'draft',
    );
    expect(sent, ['pwd\r', 'whoami\r']);
  });
}
