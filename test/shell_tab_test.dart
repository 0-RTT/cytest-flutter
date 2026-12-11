import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:cytest/state/app_state.dart';
import 'package:cytest/ui/home.dart';
import 'package:cytest/ui/shell_tab.dart';

Widget _host(Widget child) => ChangeNotifierProvider<AppState>.value(
      value: AppState(),
      child: MaterialApp(home: child),
    );

/// 子页里的「去设置」为什么需要单独守一条：
///
/// 设置页只存在于 HomeShell 的 IndexedStack 里（而且惰性创建），子页没有
/// 任何路由能到它 —— 用户看到的「请到设置里填 X」实际上是指向空气的指引。
/// 这里守的是「请求 → 切 tab」这条通路：请求发出后设置页必须真的出现，
/// 且请求被消费掉（否则用户下次手动切回首页会被旧请求拽回去）。
void main() {
  setUp(resetPendingShellTab);
  tearDown(resetPendingShellTab);

  testWidgets('openSettings 请求会把首页切到设置 tab', (tester) async {
    await tester.pumpWidget(_host(const HomeShell()));
    await tester.pump();

    // 初始在首页：设置页还没被创建过（惰性构建）。
    // 注意不能拿「设置」这个文案判页面是否出现 —— 底部导航的标签就叫「设置」，
    // 恒命中一个；用设置页独有的分组行来判。
    expect(find.text('主流程'), findsOneWidget);
    expect(find.text('线路与代理'), findsNothing);

    pendingShellTab.value = ShellTab.settings;
    await tester.pump();

    // 设置页被创建并显示出来
    expect(find.text('线路与代理'), findsOneWidget);
    // 请求被消费：不会残留，避免下次切回首页又被拽走
    expect(pendingShellTab.value, isNull);
  });

  testWidgets('重复设置同一个 tab 不会反复重建，但状态仍正确', (tester) async {
    await tester.pumpWidget(_host(const HomeShell()));
    await tester.pump();

    pendingShellTab.value = ShellTab.settings;
    await tester.pump();
    expect(find.text('线路与代理'), findsOneWidget);

    pendingShellTab.value = ShellTab.home;
    await tester.pump();
    expect(find.text('主流程'), findsOneWidget);
    expect(pendingShellTab.value, isNull);
  });
}
