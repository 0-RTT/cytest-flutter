import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:cytest/state/app_state.dart';
import 'package:cytest/ui/home.dart';
import 'package:cytest/ui/pages/fetch_page.dart';
import 'package:cytest/ui/pages/publish_page.dart';
import 'package:cytest/ui/pages/settings_page.dart';
import 'package:cytest/ui/widgets/glass.dart';

/// 系统字号放大后的结构性回归守卫。
///
/// 为什么必须有一条：全仓 `textScaler` **零处理**，版式完全依赖 M3 的默认缩放。
/// 历史上已经踩过一次「定高 32 的按钮在 2.0x 下把 35.8px 的文字挤爆」——那类
/// 缺陷在 1x 下完全看不见，真机上把字号调大才炸。
///
/// 判据用 `takeException()`（RenderFlex overflow 会进异常队列），**不匹配
/// "overflowed by N pixels" 文案** —— Flutter 改一次措辞就假绿。
///
/// 覆盖边界：本用例跑在 Ahem 下（行高 1.0），比 MiSans 的 1.326 系统性低估约
/// 33%，所以它挡的是「新增定高容器」这类结构性回归，**不能替代真机 2.0x 目视**。
Widget _host(Widget child, {AppState? state}) =>
    ChangeNotifierProvider<AppState>.value(
      value: state ?? AppState(),
      child: MaterialApp(home: child),
    );

void main() {
  Future<void> boost(WidgetTester tester, double scale) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  testWidgets('首页在 2.0x 字号下不溢出', (tester) async {
    await boost(tester, 2.0);
    await tester.pumpWidget(_host(const HomeShell()));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('抓取页在 2.0x 字号下不溢出', (tester) async {
    await boost(tester, 2.0);
    await tester.pumpWidget(_host(const FetchPage()));
    await tester.pump();
    expect(tester.takeException(), isNull);

    // 窄屏 + 放大后仍要能滚到「获取」按钮（主行动不能被挤没）
    expect(find.text('获取'), findsOneWidget);
  });

  testWidgets('设置页在 2.0x 字号下不溢出', (tester) async {
    await boost(tester, 2.0);
    await tester.pumpWidget(_host(const SettingsPage()));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('推送页在 2.0x 字号下不溢出', (tester) async {
    await boost(tester, 2.0);
    await tester.pumpWidget(_host(const PublishPage(targets: ['1.1.1.1:443'])));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('加载态在「减弱动态效果」下停掉转圈，但保留文字', (tester) async {
    await tester.pumpWidget(_host(
      const MediaQuery(
        data: MediaQueryData(disableAnimations: true),
        child: GlassLoadingProbe(),
      ),
    ));
    await tester.pump();
    expect(find.text('读取中…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });
}

/// 只用来把 GlassLoading 挂到有 MediaQuery 的树上。
class GlassLoadingProbe extends StatelessWidget {
  const GlassLoadingProbe({super.key});

  @override
  Widget build(BuildContext context) => const GlassLoading();
}
