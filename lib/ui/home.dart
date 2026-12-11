import 'dart:io';

import 'package:flutter/material.dart';

import 'phosphor_icons.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../data/xray.dart' show XrayMode;
import '../state/app_state.dart';
import 'pages/fetch_page.dart';
import 'pages/history_page.dart';
import 'pages/remote_page.dart';
import 'pages/result_page.dart';
import 'pages/settings_page.dart';
import 'pages/test_page.dart';
import 'pages/vless_test_page.dart';
import 'shell_tab.dart';
import 'widgets/glass.dart';

/// 首页专用的几个视觉常量。
///
/// 其余颜色一律走 `colorScheme` 语义色：它们与旧的硬编码灰阶**逐值相同**
/// （light 的 primary `#374151`、onSurface `#1F2937`、onSurfaceVariant
/// `#6B7280`、outlineVariant `#E5E7EB`），换成语义色只是为了深色模式
/// 不必在每个调用点写一遍 `dark ? A : B`。
class _C {
  /// 卡片圆角（比 `Glass.cardRadius` 大 2，首页卡更「圆润」）。
  static const radius = 26.0;

  /// 运行中指示点（系统绿）。只做「正在跑」的信号，不参与品牌配色。
  static const live = Color(0xFF34C759);
  static const liveDark = Color(0xFF30D158);
}

/// 主框架：首页 + 设置（底部白色导航栏）。
class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;

  /// 设置页是否被访问过。
  ///
  /// IndexedStack 会把**所有**子页都 build 一次，而 SettingsPage 是
  /// `watch<AppState>()` 的重页面 —— 只要它进过树，跑测试时每一批日志
  /// 都会把它整页重建一遍（几十个输入框/下拉）。实测这就是 cytest.exe
  /// 占用高的主因：120 目标三阶段，UI 进程 12.3s CPU，静默后只有 2.7s。
  /// 惰性创建后，没点过「设置」就不会有这棵子树。
  bool _settingsVisited = false;

  @override
  void initState() {
    super.initState();
    // 子页里的「去设置」只能发请求（见 shell_tab.dart 的注释：设置页不能当独立
    // 路由 push，否则两个实例各自自动保存）。
    pendingShellTab.addListener(_onPendingTab);
    // 诊断用：让探针能把「本地测试页」真的推到前台，
    // 否则压测时日志面板根本没被构建（LogPanel.build=0），
    // 量到的 CPU 不是用户看到的那个场景。
    if (Platform.environment['CYTEST_PROBE_OPEN'] == 'test') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
              builder: (_) => const TestPage(autoStart: false)),
        );
      });
    }
  }

  void _select(int i) {
    setState(() {
      _index = i;
      if (i == 1) _settingsVisited = true;
    });
  }

  void _onPendingTab() {
    final want = pendingShellTab.value;
    if (want == null || !mounted) return;
    // 先消费掉再切 tab：不消费的话，用户下次手动切回首页会被这条旧请求再拽回设置。
    pendingShellTab.value = null;
    _select(want == ShellTab.settings ? 1 : 0);
  }

  @override
  void dispose() {
    pendingShellTab.removeListener(_onPendingTab);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GlassBackground(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: IndexedStack(
          index: _index,
          children: [
            const _HomeTab(),
            // 没进过设置页就别建它（见 _settingsVisited 的注释）。
            if (_settingsVisited)
              const SettingsPage()
            else
              const SizedBox.shrink(),
          ],
        ),
        bottomNavigationBar: _BottomNav(
          index: _index,
          onChanged: _select,
        ),
      ),
    );
  }
}

class _BottomNav extends StatelessWidget {
  const _BottomNav({required this.index, required this.onChanged});

  final int index;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 底部导航：高度用 minHeight 而不是 height —— 定高在系统字号放大后会
    // 把图标 + 文字静默截断（1x 下内容约 37.9，仍由 58 决定，逐像素不变）。
    final active = theme.colorScheme.primary;
    final idle = theme.colorScheme.onSurfaceVariant;

    return Container(
      decoration: BoxDecoration(
        color: Glass.barFill(theme),
        border: Border(top: Glass.hairline(theme)),
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 58),
          child: Row(
            children: [
              for (var i = 0; i < _items.length; i++)
                Expanded(
                  child: InkWell(
                    onTap: () => onChanged(i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(_items[i].$1,
                              size: 21, color: i == index ? active : idle),
                          const SizedBox(height: 4),
                          Text(
                            _items[i].$2,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: i == index
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: i == index ? active : idle,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  static const _items = [
    (PhosphorIconsRegular.house, '首页'),
    (PhosphorIconsRegular.gear, '设置'),
  ];
}

/// 首页：标题栏 + 主流程四步（获取 / 本地测试 / 远程测试 / 结果与推送）+ 工具。
/// 诊断计数（性能排查用）。
int homeBuilds = 0;

class _HomeTab extends StatelessWidget {
  const _HomeTab();

  @override
  Widget build(BuildContext context) {
    homeBuilds++;
    // 只订阅首页真正会变的几个值：
    // 跑测试时日志每秒几十次变化，`watch<AppState>()` 会让整个首页跟着重建
    // （实测一次 notify ≈ 80ms，CPU 就是这么吃掉的）。record 是值比较，
    // 日志变化不影响这里。
    //
    // `linkTesting` 必须一起订阅：测速跑着的时候点「获取数据」会被 fetch_page
    // 拒掉（抓取要起单线路 Xray，会杀掉批量测速进程）。首页若对测速完全静默，
    // 用户看到的就是「按钮点了没反应」。判据按 AppState 的约定取
    // `linkTestRunning || xray.mode == batch`，不看 `xray.running`
    // （那只在单线路模式下为真）。
    final (
      usable,
      rowCount,
      running,
      fetching,
      remoteRunning,
      linkTesting,
      pushing,
      linkOk,
    ) = context.select<AppState, (int, int, bool, bool, bool, bool, bool, int)>(
      (s) => (
        s.usableCount,
        s.rows.length,
        s.running,
        s.fetching,
        s.remoteRunning,
        s.linkTestRunning || s.xray.mode == XrayMode.batch,
        s.pushing,
        s.linkOkCount,
      ),
    );
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: Colors.transparent,
      // 首页没有 AppBar，必须自己避让状态栏（top: true）；
      // 之前写 top: false 是照抄子页面的写法（那些页面有 GlassAppBar 兜着）。
      // 没有 AppBar 就没有系统 UI 样式来源：显式声明状态栏图标明暗，
      // 否则深色模式下白色图标贴在浅色背景上会看不见。
      body: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
          statusBarBrightness: dark ? Brightness.dark : Brightness.light,
        ),
        child: SafeArea(
          top: true,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
            children: [
              // ---- 标题栏 ----
              Text(
                'cytest',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.3,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 12),

              // ---- 主流程：抓取 → 本地测试 → 远程测试 → 结果与推送 ----
              _sectionLabel(context, '主流程'),
              const SizedBox(height: 8),
              // 四步都是通栏长条：同一套视觉，扫读顺序也更清楚。
              _wideCard(
                context,
                icon: PhosphorIconsRegular.cloudArrowDown,
                title: '获取数据',
                subtitle: 'Censys 拉候选',
                onTap: () => _push(context, const FetchPage()),
                running: fetching,
              ),
              const SizedBox(height: 12),
              _wideCard(
                context,
                icon: PhosphorIconsRegular.waveform,
                title: '本地测试',
                subtitle: '延迟 / 速度',
                onTap: () => _push(context, const TestPage()),
                running: running,
              ),
              const SizedBox(height: 12),
              _wideCard(
                context,
                icon: PhosphorIconsRegular.hardDrives,
                title: '远程测试',
                subtitle: '服务器跑三阶段',
                onTap: () => _push(context, const RemotePage()),
                running: remoteRunning,
              ),
              const SizedBox(height: 12),
              // 第 4 步：结果 → 链路测速 → 推送 是同一条链路（勾节点在结果页，
              // 测协议在 VLESS 页，推送在 VLESS 页底）。以前它被塞进「工具」，
              // 用户走到第 3 步就断了，只能从子页绕回去。
              _wideCard(
                context,
                icon: PhosphorIconsRegular.chartBar,
                title: '结果与推送',
                // 注意判据顺序：`running` 必须排在 `rowCount == 0` 前面。
                // `runLocal` 开头会把 rows 清空，于是三阶段正在跑的时候
                // rowCount 也是 0 —— 先判 0 就会出现「正在测试」和
                // 「暂无数据 · 先去获取」同时成立，首页主动说错话。
                subtitle: pushing
                    ? '正在推送到 GitHub…'
                    : (running
                        ? '正在测试 · 已出 $usable 条'
                        : (linkTesting
                            ? '$linkOk 条已测 · 正在测速'
                            : (rowCount == 0
                                ? '暂无数据 · 先去获取'
                                : (linkOk > 0
                                    ? '$linkOk 个可用节点 · 下一步：推送'
                                    : '$usable 条可用 · 下一步：链路测速')))),
                // 测速跑着的时候点这张卡必须落在「测速页」，不能落在结果页：
                // 进度与「取消」只在 VlessTestPage 上，而发起测速的那个实例
                // 早在返回首页时就 pop 掉了 —— 原来点进去是一个既不显示进度、
                // 也没有取消按钮的结果页，用户只能干等。
                onTap: () {
                  if (!linkTesting) {
                    _push(context, const ResultPage());
                    return;
                  }
                  final s = context.read<AppState>();
                  final links = s.settings.vlessLinks;
                  _push(
                    context,
                    VlessTestPage(
                      targets: [
                        for (final r in s.linkResults) '${r.host}:${r.port}',
                      ],
                      template: links.isEmpty ? '' : links.first,
                      attach: true,
                    ),
                  );
                },
                running: linkTesting || pushing,
              ),

              const SizedBox(height: 20),

              // ---- 工具 ----
              _sectionLabel(context, '工具'),
              const SizedBox(height: 8),
              // 只剩一张卡，所以不再用 Row + IntrinsicHeight 拼等高双列：
              // IntrinsicHeight 会为这一行额外算一次 intrinsic 布局（列表里最
              // 典型的性能杀手），而单卡通栏和主流程是同一套视觉，不需要对齐。
              _wideCard(
                context,
                icon: PhosphorIconsRegular.clockCounterClockwise,
                title: '记录',
                subtitle: '历史与存档',
                onTap: () => _push(context, const HistoryPage()),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------- 组件 ----------

  /// 分组小标题（「主流程」/「工具」）。
  Widget _sectionLabel(BuildContext context, String text) {
    final theme = Theme.of(context);
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }

  /// 首页卡：填充 + 大圆角 + 柔和投影，可整卡点击。
  ///
  /// 为什么不用 `GlassCard`：首页卡刻意不加 1px 描边（靠投影分层，大圆角才
  /// 不会出现「双重轮廓」）。除此之外与 `GlassCard` 完全同构 —— 尤其是
  /// `Material` 必须放在填充**之内**：Ink 画在最近的 `Material` 上，若
  /// `Material` 在卡片外层，涟漪会被卡片底色整块盖住，点下去毫无反馈。
  Widget _card(BuildContext context,
      {required Widget child, VoidCallback? onTap}) {
    final theme = Theme.of(context);
    final radius = BorderRadius.circular(_C.radius);
    final body = Padding(
      padding: const EdgeInsets.all(16),
      child: child,
    );
    return Container(
      decoration: BoxDecoration(
        color: Glass.fill(theme),
        borderRadius: radius,
        // 复用 Glass 的投影：深色下两道、浅色下一道（见 Glass.shadow）。
        // 手写一份会与 GlassCard 漂移，多出来的那道全透明模糊也是纯开销。
        boxShadow: Glass.shadow(theme),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: onTap == null
            ? body
            : GlassPressable(
                onTap: onTap,
                borderRadius: radius,
                child: body,
              ),
      ),
    );
  }

  /// 卡片标题：15 / w600（三档字阶里的最高一档）。
  /// 卡片标题：与设置页行标题同一档（`titleSmall`，14 / w500）。
  ///
  /// 之前是 15 / w600 —— 首页比设置页更粗更大，两页视觉权重不一致。
  /// 这里不再写死 fontFamily：字体族由 `ThemeData.fontFamily`（MiSans）统一给，
  /// 各页各写一份才会漂移。
  TextStyle _titleStyle(BuildContext context) => Theme.of(context)
      .textTheme
      .titleSmall!
      .copyWith(color: Theme.of(context).colorScheme.onSurface);

  /// 卡片副标题：与设置页行内的说明/取值同一档（`bodySmall`，12 / w400）。
  TextStyle _subStyle(BuildContext context) => Theme.of(context)
      .textTheme
      .bodySmall!
      .copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);

  /// 通栏卡：图标 + 标题 / 说明 + （可选）运行中绿点 + 箭头。
  Widget _wideCard(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool running = false,
  }) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Semantics(
      button: true,
      // 文字由子节点提供，这里只补两件读屏看不见的事：
      //   ① 「按钮」角色（InkWell 有手势但没有角色）；
      //   ② 绿点表示的「正在运行」——它只是一个 7px 的圆，TalkBack 读不到。
      // 有运行时用 label 覆盖子树，避免读成两遍同样的文字。
      label: running ? '$title，$subtitle，正在运行' : null,
      excludeSemantics: running,
      child: _card(
        context,
        onTap: onTap,
        child: Row(
          children: [
            Icon(icon, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _titleStyle(context)),
                  const SizedBox(height: 4),
                  Text(subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _subStyle(context)),
                ],
              ),
            ),
            if (running)
              Container(
                width: 7,
                height: 7,
                margin: const EdgeInsets.only(right: 8),
                decoration: BoxDecoration(
                  color: dark ? _C.liveDark : _C.live,
                  shape: BoxShape.circle,
                ),
              ),
            Icon(PhosphorIconsRegular.caretRight,
                size: 16, color: theme.colorScheme.outline),
          ],
        ),
      ),
    );
  }

  void _push(BuildContext context, Widget page) {
    Navigator.of(context).push(GlassRoute(builder: (_) => page));
  }
}
