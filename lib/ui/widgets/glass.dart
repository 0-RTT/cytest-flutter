import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 视觉系统：实心卡片 + 柔和渐变底 + 轻量转场。
///
/// **刻意不用 BackdropFilter（毛玻璃）**：它每帧都要 saveLayer + 高斯模糊，
/// 一屏 3~4 块就要付出 3~4 次全屏合成；叠加页面转场时，被移动/淡入的
/// 玻璃还得逐帧重算，表现为「点进子页卡顿 + 画面闪烁」。
/// 现在改成实心卡片：同样的圆角、描边、投影与配色，滚动与转场都是纯
/// 光栅平移，帧率稳定。
///
/// 组件：
/// - [GlassBackground]：全 App 统一的渐变底（静态绘制，不产生逐帧成本）。
/// - [GlassCard]：实心卡 + 细描边 + 柔和投影，可带按压反馈。
/// - [GlassAppBar] / [GlassBar]：透明顶栏 / 底栏 + 高光线。
/// - [GlassPressable]：按下 0.965 缩放 + 轻触感。
/// - [GlassRoute] / [GlassPageTransitionsBuilder]：260ms 淡入 + 3% 上滑。
class Glass {
  Glass._();

  /// 卡片圆角：比 M3 默认更大，接近 iOS 连续曲率的观感。
  static const double cardRadius = 24;

  /// 小组件（统计卡、日志面板）用的小圆角。
  static const double smallRadius = 14;

  /// 描边宽度：物理 1px 左右。
  static const double strokeWidth = 0.8;

  static bool _light(ThemeData theme) => theme.brightness == Brightness.light;

  /// 卡片填充：实心，浅色近白、深色近黑，保证任何背景上都清晰。
  static Color fill(ThemeData theme) =>
      _light(theme) ? const Color(0xFFFFFFFF) : const Color(0xFF1C1C1E);

  /// 卡片描边：实心细线，比渐变描边少一次 shader 计算。
  static Color stroke(ThemeData theme) =>
      _light(theme) ? const Color(0xFFE5E7EB) : const Color(0xFF2A2A2E);

  /// 顶栏 / 底栏：透明，让渐变底直接透出来（不做任何合成）。
  static Color barFill(ThemeData theme) =>
      _light(theme) ? const Color(0xFFFFFFFF) : const Color(0xFF141517);

  /// 柔和投影：幅度小、半径大，给「浮起」而不是「贴纸」的感觉。
  ///
  /// 浅色下第二道阴影的 alpha 是 0（设计稿就是单层淡影）：全透明的模糊
  /// 逐像素没有任何贡献，但每张卡都要多做一次 saveLayer + 模糊 —— 软件
  /// 光栅化下这是纯开销，所以浅色时干脆不返回它。
  static List<BoxShadow> shadow(ThemeData theme) => [
        BoxShadow(
          color: const Color(0xFF1F2937)
              .withValues(alpha: _light(theme) ? 0.05 : 0.45),
          blurRadius: 10,
          offset: const Offset(0, 2),
        ),
        if (!_light(theme))
          BoxShadow(
            color: const Color(0xFF1F2937).withValues(alpha: 0.30),
            blurRadius: 24,
            offset: const Offset(0, 8),
          ),
      ];

  /// 细分割线（顶栏底部、底栏顶部的高光线）。
  static BorderSide hairline(ThemeData theme) => BorderSide(
        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.45),
        width: 0.5,
      );
}

/// 全 App 背景：冷灰 `#F6F7F9`（深色 `#0B0C0E`），纯色不渐变。
class GlassBackground extends StatelessWidget {
  const GlassBackground({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Theme.of(context).brightness == Brightness.light
            ? const Color(0xFFF6F7F9)
            : const Color(0xFF0B0C0E),
        child: child,
      );
}

/// 实心卡片：细描边 + 柔和投影 + 大圆角。
///
/// [onTap] 非空时整卡可点，带按下缩放（[GlassPressable]）与涟漪。
/// 列表容器卡可以关掉投影（[shadow] = false），避免长列表边缘发灰。
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.padding,
    this.margin,
    this.radius = Glass.cardRadius,
    this.onTap,
    this.shadow = true,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final double radius;
  final VoidCallback? onTap;
  final bool shadow;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final borderRadius = BorderRadius.circular(radius);

    Widget content = Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: Glass.fill(theme),
        borderRadius: borderRadius,
        border: Border.all(
          color: Glass.stroke(theme),
          width: Glass.strokeWidth,
        ),
      ),
      // 透明 Material：ListTile / InkWell 的涟漪画在最近的上层 Material 上。
      // 没有这层，卡片底色会藏在 Ink 与 ListTile 之间，debug 模式直接抛
      // 「ink splashes may be invisible」断言。
      child: Material(
        type: MaterialType.transparency,
        child: onTap == null
            ? child
            : GlassPressable(
                onTap: onTap,
                borderRadius: borderRadius,
                child: child,
              ),
      ),
    );

    if (shadow) {
      content = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: Glass.shadow(theme),
        ),
        child: content,
      );
    }

    return Padding(
      padding: margin ?? EdgeInsets.zero,
      child: content,
    );
  }
}

/// 按下反馈：缩小到 0.965，110ms easeOutCubic 回弹，附轻触感。
///
/// 「跟手」的核心是**按下第一帧就有可见变化**（而不是等涟漪扩散），
/// 所以用 onHighlightChanged 驱动缩放——手指落下的同一帧就开始缩。
class GlassPressable extends StatefulWidget {
  const GlassPressable({
    super.key,
    required this.child,
    this.onTap,
    this.borderRadius,
  });

  final Widget child;
  final VoidCallback? onTap;
  final BorderRadius? borderRadius;

  @override
  State<GlassPressable> createState() => _GlassPressableState();
}

class _GlassPressableState extends State<GlassPressable> {
  bool _down = false;

  @override
  Widget build(BuildContext context) {
    return AnimatedScale(
      scale: _down ? 0.965 : 1.0,
      duration: const Duration(milliseconds: 110),
      curve: Curves.easeOutCubic,
      child: Material(
        type: MaterialType.transparency,
        borderRadius: widget.borderRadius,
        clipBehavior: widget.borderRadius != null ? Clip.antiAlias : Clip.none,
        child: InkWell(
          onTap: widget.onTap == null
              ? null
              : () {
                  HapticFeedback.selectionClick();
                  widget.onTap!();
                },
          onHighlightChanged: (v) => setState(() => _down = v),
          child: widget.child,
        ),
      ),
    );
  }
}

/// 顶栏：透明 + 底部高光线，不做模糊也不做额外合成。
///
/// 不启用 extendBodyBehindAppBar（各页布局规则已经很满，不引入新变量）。
class GlassAppBar extends StatelessWidget implements PreferredSizeWidget {
  const GlassAppBar({
    super.key,
    this.title,
    this.titleWidget,
    this.actions,
    this.leading,
    this.automaticallyImplyLeading = true,
    this.centerTitle = false,
  });

  final String? title;
  final Widget? titleWidget;
  final List<Widget>? actions;
  final Widget? leading;
  final bool automaticallyImplyLeading;
  final bool centerTitle;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 直接把 AppBar 交给 Scaffold，不要再包一层定高的 Container：
    // Scaffold 会按 `preferredSize.height + 状态栏高度` 预留空间，而 AppBar 自己
    // 也会吃一次顶部安全区 —— 外包 Container 等于把这段高度裁掉，
    // 结果标题被往下推、我们画的那条底线跑到了状态栏下面（看起来像和状态栏粘连）。
    // 底线改用 AppBar 的 shape，它参与的是 AppBar 自己的布局。
    return AppBar(
      backgroundColor: Glass.barFill(theme),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      shape: Border(bottom: Glass.hairline(theme)),
      centerTitle: centerTitle,
      automaticallyImplyLeading: automaticallyImplyLeading,
      leading: leading,
      title: titleWidget ?? Text(title ?? ''),
      actions: actions,
    );
  }
}

/// 底栏（保存条 / 推送条 / 底部导航的容器）：透明 + 顶部高光线。
class GlassBar extends StatelessWidget {
  const GlassBar({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: Glass.barFill(theme),
        border: Border(top: Glass.hairline(theme)),
      ),
      child: child,
    );
  }
}

/// 统一的空状态：图标 + 一句说明 +（可选）一个主行动。
///
/// 为什么必须统一：各页手写空态时，有的只有一行灰字、有的带按钮，用户每进一个
/// 页面都要重新判断「这里到底能不能做点什么」。结构固定成「图标 / 说明 / 行动」
/// 之后，空状态本身就在回答「下一步点哪里」。
class GlassEmptyState extends StatelessWidget {
  const GlassEmptyState({
    super.key,
    required this.icon,
    required this.message,
    this.hint,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;

  /// 主说明（一句话说清「这里为什么是空的」）。
  final String message;

  /// 补充说明（可选），比 [message] 弱一档。
  final String? hint;

  /// 主行动文案；与 [onAction] 同时给出才会渲染按钮。
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasAction = actionLabel != null && onAction != null;
    return Center(
      // 放大字号时整块要能滚，否则 2.0x 下图标 + 三行字会溢出。
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: theme.colorScheme.outline),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            if (hint != null) ...[
              const SizedBox(height: 8),
              Text(
                hint!,
                textAlign: TextAlign.center,
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
              ),
            ],
            if (hasAction) ...[
              const SizedBox(height: 20),
              FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// 零动画的页面转场：点完直接显示目标页。
///
/// 为什么不保留淡入/上滑：
/// * 桌面端的页面切换没有「物理惯性」隐喻，动画只会延迟内容出现；
/// * 无 GPU 的环境（云主机/WARP 软光栅化）一帧 30~250ms，260ms 的转场
///   实际会表现为「一卡一卡地浮上来」，比直接切更难用。
class InstantPageTransitionsBuilder extends PageTransitionsBuilder {
  const InstantPageTransitionsBuilder();

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) =>
      child;
}

/// 带「自有背景」的路由。
///
/// 页面 Scaffold 是透明的，背景来自 MaterialApp 最底层那层渐变。转场期间
/// 两页会同时绘制，新页的透明区域会透出旧页卡片，看起来像重影。
/// 这里给**每个页面自己铺一份同样的渐变**：
/// - 转场时新页是实心的，只有一次干净的交叉溶解；
/// - 渐变是静态绘制，会被缓存，不产生逐帧成本。
class GlassRoute<T> extends MaterialPageRoute<T> {
  GlassRoute({
    required super.builder,
    super.settings,
    super.maintainState,
  });

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return GlassBackground(
      child: super.buildPage(context, animation, secondaryAnimation),
    );
  }
}

/// 顶栏/页面上的浅色动作按钮。
///
/// 为什么不用实心深色：整屏是冷灰 + 白卡，一个深色胶囊在顶栏会显得很「重」，
/// 而且和正文的字重抢注意力。这里用「白底 + 1px 浅灰边 + 深灰字」，
/// 需要时靠字重（w600）而不是色块来表达「可点」。
class GlassActionButton extends StatelessWidget {
  const GlassActionButton({
    super.key,
    required this.label,
    this.icon,
    this.onPressed,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final light = theme.brightness == Brightness.light;
    final enabled = onPressed != null;
    final ink = light ? const Color(0xFF1F2937) : const Color(0xFFF3F4F6);

    // 这里**不能**给按钮定高：M3 `FilledButton` 的 `minimumSize` 是 `Size(64, 40)`，
    // 原先的 `SizedBox(height: 32)` 会在 2.0x 系统字号下把 35.8px 的文字挤爆
    // （溢出阈值只有 1.79x，Android 14 的字号上限之内就能复现）。
    // 删掉定高后高度是 `max(40, 17.9 × 字号)`，再受 `GlassAppBar`
    // （`kToolbarHeight = 56`）封顶，阈值升到约 3.13x。
    // 注意不要改写成 `minHeight: 32`：32 小于子级自身的 40 下限，是惰性约束，
    // 等于什么都没做，还会让人误以为 1x 下仍是 32。
    return FilledButton(
      onPressed: onPressed,
      style: FilledButton.styleFrom(
        backgroundColor: Colors.transparent,
        foregroundColor: enabled ? ink : ink.withValues(alpha: 0.4),
        disabledBackgroundColor: Colors.transparent,
        side: BorderSide(color: Glass.stroke(theme)),
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
        textStyle: theme.textTheme.labelLarge?.copyWith(
          fontSize: 13.5,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.1,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 15),
            const SizedBox(width: 5),
          ],
          Text(label),
        ],
      ),
    );
  }
}

/// 加载态占位：默认转圈，**系统开启「减弱动态效果」时就不转**。
///
/// 为什么需要它：不定进度环（`CircularProgressIndicator()` 不给 `value`）是
/// 60fps 持续重绘 —— 本项目历史上就有一个「不给 value 的转圈」把测试进程
/// 从 9.7s 拖到 250s（见项目记忆里的三处无限重绘）。它只在加载态出现，但记录页
/// 每次 `_reload` 都会走这条路，在软光栅/省电模式下代价是实打实的。
///
/// 关掉动画后仍然保留文字：用户得知道「在等什么」，而不是看到一片空白。
class GlassLoading extends StatelessWidget {
  const GlassLoading({super.key, this.label = '读取中…', this.size = 24});

  final String label;
  final double size;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 用 maybeOf 而不是 disableAnimationsOf：本组件在测试里也可能被挂到
    // 没有 MediaQuery 的树上，那时应当按「正常动画」处理而不是抛异常。
    final reduceMotion =
        MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!reduceMotion) ...[
            SizedBox(
              width: size,
              height: size,
              child: const CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(height: 12),
          ],
          Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
