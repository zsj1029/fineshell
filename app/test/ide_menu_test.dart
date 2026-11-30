import 'package:fineshell/ui/codicons.dart';
import 'package:fineshell/ui/ide_menu.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pump(WidgetTester tester, List<IdeMenuEntry> entries) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showIdeMenu(
              context,
              position: const Offset(100, 100),
              entries: entries,
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('显示条目，点击后执行并关闭', (tester) async {
    var chosen = '';
    await _pump(tester, [
      IdeMenuAction(
        '复制',
        icon: Codicons.copy,
        onSelected: () => chosen = 'copy',
      ),
      IdeMenuAction('粘贴', onSelected: () => chosen = 'paste'),
    ]);
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('粘贴'), findsOneWidget);

    await tester.tap(find.text('复制'));
    await tester.pumpAndSettle();
    expect(chosen, 'copy');
    expect(find.text('复制'), findsNothing);
  });

  testWidgets('禁用的条目不执行', (tester) async {
    var chosen = false;
    await _pump(tester, [
      IdeMenuAction('删除', enabled: false, onSelected: () => chosen = true),
    ]);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(chosen, isFalse);
    expect(find.text('删除'), findsOneWidget); // 菜单还开着
  });

  testWidgets('分隔线渲染成横线', (tester) async {
    await _pump(tester, [
      IdeMenuAction('一', onSelected: () {}),
      const IdeMenuSeparator(),
      IdeMenuAction('二', onSelected: () {}),
    ]);
    expect(find.text('一'), findsOneWidget);
    expect(find.text('二'), findsOneWidget);
  });
}
