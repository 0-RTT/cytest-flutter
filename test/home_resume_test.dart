import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:cytest/data/link_test.dart';
import 'package:cytest/state/app_state.dart';
import 'package:cytest/ui/home.dart';
import 'package:cytest/ui/pages/vless_test_page.dart';

Widget _host(AppState state) => ChangeNotifierProvider<AppState>.value(
      value: state,
      child: const MaterialApp(home: HomeShell()),
    );

/// 首页第 4 卡在「测速中」必须落到测速页，而不是结果页。
///
/// 这是一条真实断点：进度与「取消」只在 VlessTestPage 上，而发起测速的那个
/// 实例在用户返回首页时已经 pop 掉了。原来点这张卡进的是 ResultPage ——
/// 既不显示进度、也没有取消按钮，用户只能干等一整轮。
void main() {
  testWidgets('测速中点「结果与推送」进入测速页（可看进度/取消）', (tester) async {
    final state = AppState()
      ..linkTestRunning = true
      ..linkStage = '延迟探测'
      ..linkResults = const <LinkTestResult>[];

    await tester.pumpWidget(_host(state));
    await tester.pump();

    await tester.scrollUntilVisible(
      find.text('结果与推送'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('结果与推送'));
    await tester.pumpAndSettle();

    expect(find.byType(VlessTestPage), findsOneWidget);
    // 取消按钮只在 running 时出现（AppBar actions）
    expect(find.text('取消'), findsOneWidget);
  });

  testWidgets('没在测速时点同一张卡仍进结果页', (tester) async {
    final state = AppState();
    await tester.pumpWidget(_host(state));
    await tester.pump();

    await tester.scrollUntilVisible(
      find.text('结果与推送'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('结果与推送'));
    await tester.pumpAndSettle();

    expect(find.byType(VlessTestPage), findsNothing);
  });
}
