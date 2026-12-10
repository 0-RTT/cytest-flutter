import 'package:flutter/material.dart';

import '../phosphor_icons.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../state/app_state.dart';
import '../widgets/glass.dart';
import 'fetch_page.dart';
import 'vless_test_page.dart';

class ResultPage extends StatefulWidget {
  const ResultPage({super.key});

  @override
  State<ResultPage> createState() => _ResultPageState();
}

class _ResultPageState extends State<ResultPage> {
  /// 勾选的行索引；默认全选可用节点，保持旧版「一键用全部」的行为。
  final Set<int> _selected = <int>{};

  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_initialized) return;
    _initialized = true;
    final rows = context.read<AppState>().rows;
    for (var i = 0; i < rows.length; i++) {
      if ((rows[i]['Reason'] ?? '').isEmpty) _selected.add(i);
    }
  }

  List<String> _targets(List<Map<String, String>> rows) {
    final out = <String>[];
    for (final i in _selected.toList()..sort()) {
      if (i < 0 || i >= rows.length) continue;
      final r = rows[i];
      if ((r['Reason'] ?? '').isNotEmpty) continue;
      final ip = r['IP'] ?? '';
      final port = r['Port'] ?? '';
      if (ip.isNotEmpty && port.isNotEmpty) out.add('$ip:$port');
    }
    return out;
  }

  /// 进入 VLESS 测试页：本地测速只证明 IP:port 通，真正能不能用要跑协议测速。
  /// 推送入口挪到测试页里 —— 只有测速成功的节点才有资格被推送。
  void _openTest() {
    final state = context.read<AppState>();
    final targets = _targets(state.rows);
    if (targets.isEmpty) {
      _toast(context, '先勾选至少一个测速成功的节点');
      return;
    }
    final template = state.settings.vlessLinks.isNotEmpty
        ? state.settings.vlessLinks.first
        : '';
    Navigator.of(context).push(
      GlassRoute(
        builder: (_) => VlessTestPage(
          targets: targets,
          template: template,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 不要 `watch<AppState>()`：结果页通常**压在 VLESS 测试页下面**，
    // 测速期间日志每秒刷几次，整页 watch 会让这张几十行的列表跟着重建
    // （维护状态的路由仍然在树里，照样收到通知）。
    // 这里只订阅「跑完才会变」的四个值，record 是值比较，日志变化不影响。
    final (rows, usableCount, fastestSpeed, averageLatency) =
        context.select<AppState, (List<Map<String, String>>, int, double, int)>(
      (s) => (s.rows, s.usableCount, s.fastestSpeed, s.averageLatency),
    );
    final theme = Theme.of(context);

    if (rows.isEmpty) {
      return Scaffold(
        appBar: const GlassAppBar(title: '结果'),
        // 底部 SafeArea：Scaffold 的 body 不避让系统手势条 / 三键导航。
        body: SafeArea(
          top: false,
          // 空状态必须有下一步：只写一句「还没有结果」等于把用户留在死路上
          // （首页到这里是第 4 步，往回走要经过 3 个页面）。
          child: GlassEmptyState(
            icon: PhosphorIconsRegular.chartBar,
            message: '还没有结果',
            hint: '抓一份 Censys 数据并跑一次测试，结果会自动回到这里；'
                '已跑过的记录也能在「记录」里重新打开。',
            actionLabel: '去获取数据',
            onAction: () => Navigator.of(context).push(
              GlassRoute(builder: (_) => const FetchPage()),
            ),
          ),
        ),
      );
    }

    final picked = _targets(rows).length;

    return Scaffold(
      appBar: GlassAppBar(
        titleWidget: Text('结果 · ${rows.length} 条'),
        actions: [
          TextButton.icon(
            onPressed: picked == 0 ? null : _openTest,
            icon: const Icon(PhosphorIconsRegular.flask, size: 17),
            label: Text('测试 ($picked)'),
          ),
          PopupMenuButton<String>(
            onSelected: (v) => _onAction(context, v),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'csv', child: Text('导出 CSV（复制）')),
            ],
          ),
        ],
      ),
      // 底部 SafeArea：Scaffold 的 body 不避让系统手势条 / 三键导航。
      // top: false —— 顶部已由 AppBar 处理。
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  _stat(theme, '可用', '$usableCount'),
                  const SizedBox(width: 8),
                  _stat(
                      theme, '最快', '${fastestSpeed.toStringAsFixed(2)} MiB/s'),
                  const SizedBox(width: 8),
                  _stat(theme, '均延迟', '$averageLatency ms'),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Row(
                children: [
                  Text('勾选要推送的节点',
                      style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant)),
                  const Spacer(),
                  TextButton(
                    onPressed: () => setState(() {
                      if (_selected.length == usableCount) {
                        _selected.clear();
                      } else {
                        for (var i = 0; i < rows.length; i++) {
                          if ((rows[i]['Reason'] ?? '').isEmpty) {
                            _selected.add(i);
                          }
                        }
                      }
                    }),
                    child:
                        Text(_selected.length == usableCount ? '取消全选' : '全选可用'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                child: GlassCard(
                  shadow: false,
                  padding: EdgeInsets.zero,
                  child: ListView.separated(
                    // 底部 12 让最后一行远离卡片圆角。
                    padding: const EdgeInsets.only(bottom: 12),
                    itemCount: rows.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final r = rows[i];
                      final ok = (r['Reason'] ?? '').isEmpty;
                      final speed =
                          double.tryParse(r['Speed (MiB/s)'] ?? '') ?? 0;
                      return ListTile(
                        dense: true,
                        onTap: ok
                            ? () => setState(() {
                                  if (_selected.contains(i)) {
                                    _selected.remove(i);
                                  } else {
                                    _selected.add(i);
                                  }
                                })
                            : null,
                        leading: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Checkbox 只作选中指示：整行点击统一由 ListTile.onTap
                            // 处理，否则 checkbox 与行会各切一次、等于没变。
                            IgnorePointer(
                              child: SizedBox(
                                width: 22,
                                height: 22,
                                child: Checkbox(
                                  value: _selected.contains(i),
                                  onChanged: ok ? (_) {} : null,
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Text('${i + 1}',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures()
                                  ],
                                )),
                          ],
                        ),
                        // 长地址 / 长 Reason 会顶破 ListTile，单行省略。
                        title: Text(
                          '${r['IP']}:${r['Port']}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            // monospace 不含中文字形，缺 fallback 时含中文的行会显示方块
                            fontFamilyFallback: const ['sans-serif'],
                            fontSize: 13,
                            color: ok ? null : theme.hintColor,
                          ),
                        ),
                        subtitle: ok
                            ? Text('${r['Latency (ms)']} ms',
                                style: TextStyle(
                                    fontSize: 12,
                                    color: theme.colorScheme.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ]))
                            : Text(
                                r['Reason'] ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 12,
                                    color: theme.colorScheme.onSurfaceVariant),
                              ),
                        trailing: ok
                            ? Text(
                                speed > 0
                                    ? '${speed.toStringAsFixed(2)} MiB/s'
                                    : '—',
                                style: TextStyle(
                                    color: theme.colorScheme.primary,
                                    fontSize: 12,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures()
                                    ]),
                              )
                            : const SizedBox.shrink(),
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _stat(ThemeData theme, String label, String value) => Expanded(
        child: Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    )),
                const SizedBox(height: 4),
                // 等宽数字：三张卡并排，读数一变（1.24 → 0.98）比例数字
                // 会让整段宽度跳动，看起来像在抖。
                Text(value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
              ],
            ),
          ),
        ),
      );

  Future<void> _onAction(BuildContext context, String action) async {
    if (action != 'csv') return;
    final state = context.read<AppState>();
    final buf = StringBuffer('IP,Port,Latency (ms),Speed (MiB/s),Reason\n');
    for (final r in state.rows) {
      buf.writeln(
          '${r['IP']},${r['Port']},${r['Latency (ms)']},${r['Speed (MiB/s)']},${r['Reason']}');
    }
    await Clipboard.setData(ClipboardData(text: buf.toString()));
    _toast(context, 'CSV 已复制到剪贴板');
  }

  void _toast(BuildContext context, String msg) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }
}
