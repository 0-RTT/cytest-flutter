import 'package:flutter/material.dart';

import '../phosphor_icons.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../data/link_result_sort.dart';
import '../../data/link_test.dart';
import '../../data/node_template.dart';
import '../../data/vless.dart';
import '../../state/app_state.dart';
import '../shell_tab.dart';
import '../widgets/glass.dart';
import '../widgets/log_panel.dart';
import 'publish_page.dart';

/// VLESS 测试页：把结果页选中的 `ip:port` × 模板展开成 vless 链接，
/// 跑一遍链路测速（先延迟后速度），再把勾选的节点送进推送页。
///
/// 与「本地测试」的区别：本地测试走 Go 引擎测裸 IP 的 TCP 连通性/下载速度；
/// 这里是真起 Xray 用 VLESS 协议测端到端，结果才代表「这条线路能不能用」。
class VlessTestPage extends StatefulWidget {
  const VlessTestPage({
    super.key,
    required this.targets,
    required this.template,
    this.attach = false,
  });

  /// 从结果页带过来的 `ip:port` 列表。
  final List<String> targets;

  /// vless 模板链接（含 host:port 槽位）。
  final String template;

  /// true = 从首页「测速中」直接进来（只为看进度 / 取消）。
  ///
  /// 此时 targets 是从当前结果推出来的、template 可能为空，页面**不该**再对
  /// 用户喊「目标列表为空 / 没有模板」—— 他并没有要开始新一轮，只是来看进度。
  final bool attach;

  @override
  State<VlessTestPage> createState() => _VlessTestPageState();
}

class _VlessTestPageState extends State<VlessTestPage> {
  /// 当前排序维度：默认按延迟（先看谁连得上，再看速度）。
  LinkResultSort _sort = LinkResultSort.latency;

  /// 选中项按 `host:port` 记录：排序会改变下标，用 key 才不会串行。
  final Set<String> _selectedKeys = <String>{};

  /// 是否已按「测速成功」做过一次默认全选（进入页面 / 每轮测速结束后）。
  bool _selectionReady = false;

  final _logScroll = ScrollController();
  bool _stickToBottom = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_selectionReady) return;
    final results = context.read<AppState>().linkResults;
    if (results.isEmpty) return;
    _selectionReady = true;
    _applyDefaultSelection(results);
  }

  @override
  void dispose() {
    _logScroll.dispose();
    super.dispose();
  }

  bool get _templateMissing => widget.template.trim().isEmpty;
  bool get _targetsMissing => widget.targets.isEmpty;
  bool get _invalid => _templateMissing || _targetsMissing;

  void _applyDefaultSelection(List<LinkTestResult> results) {
    _selectedKeys
      ..clear()
      ..addAll(
          results.where((r) => r.hasSpeed && _selectable(r)).map((r) => r.key));
  }

  Future<void> _run() async {
    if (_invalid) return;
    final links = expandTemplate(widget.template, widget.targets);
    if (links.isEmpty) {
      _toast('模板里没有可展开的节点，检查模板是否含 host:port');
      return;
    }
    final state = context.read<AppState>();
    // 把出站参数写进日志：排查「全部 TLS 握手失败」时，第一眼要看的就是
    // 内核到底拿哪个 SNI、哪种传输去握的手（IDN 会被自动转成 punycode）。
    final first = Vless.tryParse(links.first);
    if (first != null) {
      final sni = effectiveSni(first);
      state.pushLog('▶ 出站：${first.network} · ${first.security} · '
          'SNI=${sni.isEmpty ? '（空，内核用节点地址）' : sni} · '
          '节点 ${first.host}:${first.port}');
    }
    setState(() => _selectionReady = false);
    final ok = await state.runLinkTest(links, mode: LinkTestMode.auto);
    if (!mounted) return;
    final fails = state.linkResults
        .where((r) => (r.error ?? '').startsWith('TLS 握手失败'))
        .length;
    if (fails > 0 && fails == state.linkResults.length) {
      state.pushLog('✗ 全部 TLS 握手失败：节点端口不是 TLS、或模板的 sni/host '
          '与该节点不匹配。上面那行「出站」标了本次实际使用的 SNI。');
    }
    setState(() {
      _applyDefaultSelection(state.linkResults);
      _selectionReady = true;
    });
    if (!ok) {
      final error = state.linkTestError;
      if (error != null && error.isNotEmpty) _toast(error);
    }
  }

  /// 可勾选的条目：探测完成且成功（没有 error、非取消态），host/port 可解析。
  /// pending/running 也排除：还没测完的节点不该进推送。
  bool _selectable(LinkTestResult r) =>
      r.ok && r.state == ProbeState.done && r.host.isNotEmpty && r.port > 0;

  List<String> _selectedTargets(List<LinkTestResult> results) {
    final out = <String>[];
    for (final r in results) {
      if (!_selectedKeys.contains(r.key)) continue;
      if (!_selectable(r)) continue;
      out.add('${r.host}:${r.port}');
    }
    return out;
  }

  void _toggle(String key) {
    setState(() {
      if (!_selectedKeys.remove(key)) _selectedKeys.add(key);
    });
  }

  void _toggleAll(List<LinkTestResult> results) {
    final selectable = results.where(_selectable).map((r) => r.key).toList();
    final allSelected =
        selectable.isNotEmpty && selectable.every(_selectedKeys.contains);
    setState(() {
      if (allSelected) {
        _selectedKeys.clear();
      } else {
        _selectedKeys
          ..clear()
          ..addAll(selectable);
      }
    });
  }

  void _push(List<LinkTestResult> results) {
    final targets = _selectedTargets(results);
    if (targets.isEmpty) {
      _toast('先勾选至少一个测速成功的节点');
      return;
    }
    Navigator.of(context).push(
      GlassRoute(
        builder: (_) => PublishPage(
          targets: targets,
          template: widget.template,
        ),
      ),
    );
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  void _autoScrollLogs() {
    if (!_stickToBottom || !_logScroll.hasClients) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_logScroll.hasClients) {
        _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
      }
    });
  }

  void _jumpToLatest() {
    setState(() => _stickToBottom = true);
    if (_logScroll.hasClients) {
      _logScroll.jumpTo(_logScroll.position.maxScrollExtent);
    }
  }

  Future<void> _copyLogs() async {
    final state = context.read<AppState>();
    await Clipboard.setData(ClipboardData(text: state.logs.join('\n')));
    if (mounted) _toast('日志已复制');
  }

  @override
  Widget build(BuildContext context) {
    // 不整页 watch：测一条线路会打十几行日志，而结果只在单条落定时变一次。
    // 日志由 [_LogSection] 自己订阅，页面只订阅「结果 / 阶段 / 错误」。
    final state = context.read<AppState>();
    final (results, running, stage, error) =
        context.select<AppState, (List<LinkTestResult>, bool, String, String?)>(
      (s) => (s.linkResults, s.linkTestRunning, s.linkStage, s.linkTestError),
    );
    final theme = Theme.of(context);

    final sorted = sortLinkResults(results, sort: _sort);
    final selectedCount = _selectedTargets(results).length;

    return Scaffold(
      appBar: GlassAppBar(
        title: '测试',
        actions: [
          if (running)
            TextButton(
              onPressed: state.cancelLinkTest,
              child:
                  Text('取消', style: TextStyle(color: theme.colorScheme.error)),
            ),
        ],
      ),
      // 底部 SafeArea：body 不自动避让系统手势条 / 三键导航；top 由 AppBar 处理。
      body: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: _headerCard(theme, results, stage, running),
            ),
            if (_invalid && !widget.attach)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _targetsMissing
                            ? '目标列表为空：返回结果页重新勾选节点后再进入'
                            : '没有可用的 vless 模板：先在设置里填一条',
                        style: TextStyle(
                            color: theme.colorScheme.error, fontSize: 12),
                      ),
                    ),
                    if (_templateMissing)
                      TextButton(
                        onPressed: () => openSettings(context),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: const Text('去设置'),
                      ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: _toolbar(theme, sorted, running),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: _resultList(theme, sorted, running),
              ),
            ),
            SizedBox(
              height: 170,
              child: _LogSection(
                scrollController: _logScroll,
                running: running,
                onJumpToLatest: _jumpToLatest,
                onCopy: _copyLogs,
                onAutoScroll: _autoScrollLogs,
              ),
            ),
            if (error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(error,
                    style: TextStyle(
                        color: theme.colorScheme.error, fontSize: 12)),
              ),
          ],
        ),
      ),
      bottomNavigationBar: GlassBar(
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: FilledButton.icon(
              key: const ValueKey('vless_test_push'),
              onPressed: running || _invalid || selectedCount == 0
                  ? null
                  : () => _push(results),
              icon: const Icon(PhosphorIconsRegular.paperPlaneRight, size: 18),
              label: Text('推送 ($selectedCount)'),
            ),
          ),
        ),
      ),
    );
  }

  Widget _headerCard(ThemeData theme, List<LinkTestResult> results,
      String stage, bool running) {
    final done = results
        .where((r) =>
            r.state == ProbeState.done ||
            r.state == ProbeState.failed ||
            r.state == ProbeState.cancelled)
        .length;
    return GlassCard(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(PhosphorIconsRegular.flask,
                  size: 17, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Text('VLESS 测试', style: theme.textTheme.titleSmall),
              const Spacer(),
              Text('${widget.targets.length} 个目标',
                  style: theme.textTheme.labelSmall),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            _templateMissing ? '未配置模板' : '模板已就绪 · ${widget.template.length} 字符',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall
                ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              FilledButton.icon(
                onPressed: running || _invalid ? null : _run,
                icon: Icon(
                  results.isEmpty
                      ? PhosphorIconsRegular.play
                      : PhosphorIconsRegular.arrowClockwise,
                  size: 18,
                ),
                label: Text(
                  running ? '测速中…' : (results.isEmpty ? '开始测试' : '重新测试'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  stage.isEmpty ? '待开始' : '$stage · $done/${results.length}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _toolbar(
    ThemeData theme,
    List<LinkTestResult> sorted,
    bool running,
  ) {
    final selectable =
        sorted.where(_selectable).map((r) => r.key).toList(growable: false);
    final allSelected =
        selectable.isNotEmpty && selectable.every(_selectedKeys.contains);
    return Row(
      children: [
        SegmentedButton<LinkResultSort>(
          segments: [
            for (final sort in LinkResultSort.values)
              ButtonSegment(value: sort, label: Text(sort.label)),
          ],
          selected: <LinkResultSort>{_sort},
          // 测速进行中禁止切换排序：正在刷新的行会跳来跳去。
          onSelectionChanged:
              running ? null : (s) => setState(() => _sort = s.first),
          showSelectedIcon: false,
          style: const ButtonStyle(visualDensity: VisualDensity.compact),
        ),
        const Spacer(),
        TextButton(
          onPressed:
              running || selectable.isEmpty ? null : () => _toggleAll(sorted),
          child: Text(allSelected ? '取消全选' : '全选'),
        ),
      ],
    );
  }

  Widget _resultList(
    ThemeData theme,
    List<LinkTestResult> sorted,
    bool running,
  ) {
    if (sorted.isEmpty) {
      return GlassEmptyState(
        icon: PhosphorIconsRegular.waveform,
        message: '还没有测速结果',
        hint: _invalid ? '目标或模板缺失，先补齐再回来跑。' : '点上面的「开始测试」跑一轮：先测延迟，再测速度。',
        actionLabel: _invalid || running ? null : '开始测试',
        onAction: _invalid || running ? null : () => _run(),
      );
    }
    // 结果列表在测速期间会逐行刷新，独立成层避免把整页拖进重绘。
    return RepaintBoundary(
      child: GlassCard(
        shadow: false,
        padding: EdgeInsets.zero,
        child: ListView.separated(
          // 底部 12 让最后一行远离卡片圆角，不再像被切掉。
          padding: const EdgeInsets.only(bottom: 12),
          itemCount: sorted.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (_, i) {
            final r = sorted[i];
            final canSelect = _selectable(r);
            final selected = _selectedKeys.contains(r.key);
            return ListTile(
              dense: true,
              onTap: running || !canSelect ? null : () => _toggle(r.key),
              leading: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IgnorePointer(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: Checkbox(
                        value: selected,
                        onChanged: canSelect ? (_) {} : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Text('${i + 1}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      )),
                ],
              ),
              title: Text(
                r.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontFamilyFallback: const ['sans-serif'],
                  color: canSelect ? null : theme.colorScheme.onSurfaceVariant,
                ),
              ),
              subtitle: Text(
                r.error == null
                    ? '${r.host}:${r.port}'
                    : '${r.host}:${r.port} · ${r.error}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontFamily: 'monospace',
                  fontFamilyFallback: const ['sans-serif'],
                  color: r.error != null
                      ? theme.colorScheme.error
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
              trailing: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    _speedText(r),
                    style: TextStyle(
                      fontSize: 12,
                      color: r.hasSpeed
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  Tooltip(
                    message: '建连后一跳往返（与 v2rayN「真连接延迟」同口径）',
                    child: Text(
                      r.latencyKnown ? '${r.latencyMs} ms' : '—',
                      style: TextStyle(
                        fontSize: 12,
                        color: theme.colorScheme.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  /// 速度列文案：未测绝不显示 0.00。
  String _speedText(LinkTestResult r) {
    if (r.state == ProbeState.cancelled) return '已取消';
    if (r.error != null) return '失败';
    if (!r.hasSpeed) return '未测';
    return '${(r.speedMib ?? 0).toStringAsFixed(2)} MiB/s';
  }
}

/// 测速日志区：**只**订阅 `logs`。
///
/// 页面本身用 `select` 订阅结果，日志不再触发整页（标题卡 + 排序条 + 几十行
/// 结果）重建；这一层只重建日志面板，并且被 `RepaintBoundary` 圈住，
/// 周围的静止区域不会被拖进重绘。
class _LogSection extends StatelessWidget {
  const _LogSection({
    required this.scrollController,
    required this.running,
    required this.onJumpToLatest,
    required this.onCopy,
    required this.onAutoScroll,
  });

  final ScrollController scrollController;
  final bool running;
  final VoidCallback onJumpToLatest;
  final Future<void> Function() onCopy;
  final VoidCallback onAutoScroll;

  @override
  Widget build(BuildContext context) {
    // `logs` 是原地追加的 List，直接 `select(s.logs)` 比引用永远不变 ——
    // 所以订阅 `(长度, 列表)` 这个 record：长度一变就重建，而列表引用恒定，
    // 于是「结果落定 / 阶段切换」这类无关通知不会再拖这个面板重画。
    final (_, logs) = context.select<AppState, (int, List<String>)>(
      (s) => (s.logs.length, s.logs),
    );
    // 自动滚动必须由「日志驱动的重建」触发：页面已经不再因日志重建，
    // 放在页面 build 里会永远等不到下一次滚动。
    onAutoScroll();
    return RepaintBoundary(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: LogPanel(
          key: const ValueKey('vless_test_log_card'),
          title: '测速日志',
          lines: logs,
          running: running,
          emptyText: '尚未开始测试',
          scrollController: scrollController,
          onJumpToLatest: onJumpToLatest,
          onCopy: onCopy,
        ),
      ),
    );
  }
}
