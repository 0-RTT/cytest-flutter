import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 「优选 IP 测速必须直连」这条契约的回归测试。
///
/// 背景（2026-11-18 真实事故）：设置页曾有一个「测速代理」输入框，值被写进
/// pipeline 的 `httpProxy`。用户按自己的理解填了 `101.34.32.230:22304`
/// （实测：明文 CONNECT → Cloudflare 400；SOCKS5 → invalid version；
/// TLS 上做 CONNECT → TLS alert 40，即「按 SNI 分流的 TLS 入口」，
/// 根本不是 HTTP 代理），于是 553 条候选每一条都在 dialTunnelViaProxy 处
/// 拿到 400，结果页 100% 显示「代理隧道失败」，一键测试彻底失效。
///
/// 引擎 config.json 的字段集里没有 httpProxy，
/// `LocalSpeedRunner.startProcess()` 的参数只有
/// `-only-speed -targets -config -result`，引擎侧全量 grep `httpProxy`
/// 零命中 —— 优选 IP 测速是**无条件直连**的。
///
/// 所以这里钉住三件事：
/// 1. 交给引擎的 config.json 不含 httpProxy；
/// 2. 设置页不再提供该输入项，也不再往 settings 写；
/// 3. lib/ 下除了 settings.dart 的兼容性声明外，没有第二处碰它。
void main() {
  late String pipelineSrc;
  late String settingsPageSrc;
  late String settingsSrc;

  setUpAll(() {
    pipelineSrc = File('lib/data/pipeline.dart').readAsStringSync();
    settingsPageSrc =
        File('lib/ui/pages/settings_page.dart').readAsStringSync();
    settingsSrc = File('lib/core/settings.dart').readAsStringSync();
  });

  /// 截出引擎 config.json 的**字段集定义**。
  ///
  /// 口径已收敛到 `AppSettings.toEngineJson()`（pipeline 与 remote 共用一份，
  /// 见 pipeline.dart:205 的注释），所以断言对象也跟着搬到 settings.dart——
  /// 否则测的是副本，副本漂移测不出来。
  ///
  /// 切片边界：`toEngineJson` 的文档注释在签名**之前**（不进切片），
  /// `toJson` 的文档注释在签名**之后**（也不进切片），所以切片里恰好只有
  /// 那 8 个字段字面量。
  String configJsonBody() {
    final start = settingsSrc.indexOf('Map<String, Object?> toEngineJson(');
    expect(start, greaterThan(-1), reason: '找不到 toEngineJson，本测试已失效');
    final end = settingsSrc.indexOf('Map<String, dynamic> toJson(', start);
    expect(end, greaterThan(start), reason: 'toEngineJson 之后找不到 toJson');
    return settingsSrc.substring(start, end);
  }

  /// 截出 pipeline 里 `_configJson` 的函数体，用来证明它**只做转发**。
  ///
  /// 为什么要单独钉这条：字段表搬到 settings.dart 之后，pipeline 这边一旦有人
  /// 图省事把字面量再抄一份回来，就又变成两份真相——加字段时只改一边，
  /// 「服务器上跑」和「本机跑」口径漂移，而两边的测试各自断言、谁都不会红。
  String pipelineConfigBody() {
    final start = pipelineSrc.indexOf('static String _configJson(');
    expect(start, greaterThan(-1), reason: '找不到 _configJson，本测试已失效');
    final end = pipelineSrc.indexOf(
        'static Future<List<Map<String, String>>> _readCsv(', start);
    expect(end, greaterThan(start), reason: '_configJson 之后找不到 _readCsv');
    return pipelineSrc.substring(start, end);
  }

  test('交给引擎的 config.json 不含 httpProxy（测速直连）', () {
    final body = configJsonBody();
    expect(body, contains("'speedTestURL'"), reason: 'config 必须仍带测速地址');
    expect(body, isNot(contains('httpProxy')),
        reason: '一旦写回 httpProxy，非 HTTP 代理的地址会让全部候选报「代理隧道失败」');
  });

  test('config.json 的字段集与引擎约定一致', () {
    final body = configJsonBody();
    // 引擎 configJson 的全部字段（口径见文件头注释）。
    for (final key in [
      'speedTestURL',
      'dialTimeout',
      'downloadTimeout',
      'maxLatencyConcurrency',
      'maxSpeedConcurrency',
      'maxLatency',
      'MaxSha1Concurrency',
    ]) {
      expect(body, contains("'$key'"), reason: '缺少同名字段 $key');
    }
  });

  test('pipeline 的 _configJson 只转发 toEngineJson()，不复制字段表', () {
    final body = pipelineConfigBody();
    expect(body, contains('toEngineJson()'),
        reason: '字段集必须来自 AppSettings.toEngineJson()（唯一真相）');
    // 用带引号的写法判：文档注释里提到 speedTestURL 是允许的（不带引号），
    // 只有真正的字段字面量 `'speedTestURL':` 才算复制字段表。
    expect(body, isNot(contains("'speedTestURL'")),
        reason: 'pipeline 里不该再抄一份字段表，否则与 remote/settings 三方漂移');
    expect(body, isNot(contains("'dialTimeout'")),
        reason: '同上：字段字面量只允许出现在 settings.toEngineJson()');
  });

  test('设置页不再提供「测速代理」输入项', () {
    expect(settingsPageSrc, isNot(contains("_text('测速代理'")),
        reason: '输入项必须移除，否则用户填错地址又把整轮测试打成假失败');
    expect(settingsPageSrc, isNot(contains('s.httpProxy')),
        reason: '设置页不该再读写已停用的字段');
  });

  test('lib/ 下除 settings.dart 的兼容声明外，没有第二处引用 httpProxy', () {
    // 只统计「代码行」：注释里提到 httpProxy 是合理的（本仓库多处文档在解释
    // 为什么不能用它），不能算违规。所以先剥掉 // /// /* * 开头的行。
    final hits = <String>[];
    for (final entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('settings.dart')) continue;
      final codeLines = entity
          .readAsStringSync()
          .split('\n')
          .map((l) => l.trim())
          .where((l) =>
              l.isNotEmpty &&
              !l.startsWith('//') &&
              !l.startsWith('*') &&
              !l.startsWith('/*'))
          .where((l) => l.contains('httpProxy'));
      if (codeLines.isNotEmpty) {
        hits.add('${entity.path}（${codeLines.length} 行）');
      }
    }
    expect(hits, isEmpty, reason: '这些文件仍在代码中引用已停用的测速代理：${hits.join('、')}');
  });

  test('settings.dart 保留字段以兼容旧配置/备份，并注明已停用', () {
    expect(settingsSrc, contains('String httpProxy;'),
        reason: '删字段会让旧 settings.json / 备份导入时报「取值失败」，先保留声明');
    final idx = settingsSrc.indexOf('String httpProxy;');
    expect(idx, greaterThan(-1));

    // 向上回溯收集紧邻的连续 /// 注释块（遇到普通代码行即停）。
    final docLines = <String>[];
    for (final raw in settingsSrc.substring(0, idx).split('\n').reversed) {
      final t = raw.trim();
      if (t.isEmpty) continue;
      if (!t.startsWith('///')) break;
      docLines.add(t);
    }
    final doc = docLines.join('\n');
    expect(doc, isNotEmpty, reason: '字段上方必须有说明，否则下一个人会把它接回 UI');
    expect(doc, contains('已停用'), reason: '字段留着却没有任何标注，下一个人必然又把 UI 接回来');
    expect(doc, contains('直连'));
  });
}
