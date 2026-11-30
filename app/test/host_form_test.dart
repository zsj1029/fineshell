import 'package:fineshell/hosts/host_form.dart';
import 'package:fineshell/ui/compact_field.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _pumpForm(
  WidgetTester tester, {
  bool secretsAvailable = true,
  bool hasSavedPassword = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: HostForm(
          secretsAvailable: secretsAvailable,
          hasSavedPassword: hasSavedPassword,
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('默认（跟随 ssh 配置）不显示密码框', (tester) async {
    await _pumpForm(tester);
    expect(find.byType(CompactField), findsNWidgets(5)); // 名称/主机/用户名/端口/分组
    expect(find.text('连接时使用的密码'), findsNothing);
  });

  testWidgets('选「密码」后出现密码框与保存勾选', (tester) async {
    await _pumpForm(tester);
    await tester.tap(find.text('密码').first);
    await tester.pump();
    expect(find.text('保存密码（加密保存在本机）'), findsOneWidget);
    expect(
      find.text('Windows 用 DPAPI 按当前用户加密，其它平台存系统钥匙串；不写进主机配置。'),
      findsOneWidget,
    );
  });

  testWidgets('没有钥匙串时勾选被禁用并说明原因', (tester) async {
    await _pumpForm(tester, secretsAvailable: false);
    await tester.tap(find.text('密码').first);
    await tester.pump();
    expect(find.text('本机没有可用的钥匙串，密码不会被保存'), findsOneWidget);
  });

  testWidgets('已保存过密码时提示留空保持不变', (tester) async {
    await _pumpForm(tester, hasSavedPassword: true);
    await tester.tap(find.text('密码').first);
    await tester.pump();
    expect(find.text('已保存；留空保持不变'), findsOneWidget);
  });

  testWidgets('主机为空时保存被拦下并提示', (tester) async {
    await _pumpForm(tester);
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('主机地址不能为空'), findsOneWidget);
  });

  testWidgets('填好主机可以保存，返回的配置带上地址', (tester) async {
    HostFormResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showHostForm(context);
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(CompactField).at(1),
      'user@10.0.0.5:2222',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(result, isNotNull);
    expect(result!.profile.host, '10.0.0.5');
    expect(result!.profile.port, 2222);
    expect(result!.profile.username, 'user');
    expect(result!.password, isNull);
  });

  testWidgets('勾选保存密码必须填写密码', (tester) async {
    await _pumpForm(tester);
    await tester.tap(find.text('密码').first);
    await tester.pump();
    await tester.enterText(find.byType(CompactField).at(1), '10.0.0.5');
    await tester.tap(find.text('保存密码（加密保存在本机）'));
    await tester.pump();
    await tester.tap(find.text('保存').last);
    await tester.pump();
    expect(find.text('勾选了「保存密码」，请填写密码'), findsOneWidget);
  });

  testWidgets('回车不会把对话框关掉（由外层的实际对话框负责）', (tester) async {
    await _pumpForm(tester);
    await tester.enterText(find.byType(CompactField).at(1), '10.0.0.5');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    // 独立渲染时没有外层路由可 pop，只是验证不抛异常。
    expect(tester.takeException(), isNull);
  });
}
