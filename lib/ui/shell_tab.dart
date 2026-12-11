import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// 首页底部导航的两个 tab。
enum ShellTab { home, settings }

/// 「请 shell 切到某个 tab」的一次性请求。
///
/// 为什么不用 `Navigator.push(SettingsPage())`：
///  1. `SettingsPage` 自己的 Scaffold 是 `automaticallyImplyLeading: false`
///     （它在 IndexedStack 里，本来就不需要返回键）—— 一旦当独立路由 push
///     进去，用户就没有任何返回入口；
///  2. 更实际的问题是会同时存在**两个** SettingsPage 实例：各自持一份表单快照、
///     各自自动保存，同一个字段会被两边反复覆写（"只写脏字段"的护栏只对单个
///     实例成立）。
/// 所以这里只发一个「切 tab」的请求，由 shell 自己 pop 回根、把 tab 切过去，
/// 页面实例始终只有一个。
final ValueNotifier<ShellTab?> pendingShellTab = ValueNotifier<ShellTab?>(null);

/// 从任意子页回到首页并打开设置。
///
/// 用法：`TextButton(onPressed: () => openSettings(context), child: Text('去设置'))`
void openSettings(BuildContext context) {
  pendingShellTab.value = ShellTab.settings;
  Navigator.of(context).popUntil((route) => route.isFirst);
}

/// 仅供测试：丢掉悬而未决的请求，避免用例之间互相污染。
@visibleForTesting
void resetPendingShellTab() => pendingShellTab.value = null;
