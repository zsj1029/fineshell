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
