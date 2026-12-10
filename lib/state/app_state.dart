import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/bin.dart';
import '../core/paths.dart';
import '../core/settings.dart';
import '../core/time_fmt.dart';
import '../data/censys_json.dart';
import '../data/censys_windows.dart' show disposeCensysWebViewEnvs;
import '../data/history.dart';
import '../data/link_test.dart';
import '../data/link_test_store.dart';
import '../data/pipeline.dart';
import '../data/proxy_ip_csv.dart';
import '../data/vless.dart';
import '../data/xray.dart';

/// 全局状态：设置、线路、测试运行、结果。与 Android 端 TestViewModel 的职责对齐。
class AppState extends ChangeNotifier {
  /// [runner] 仅供单测注入（默认按真实 [xray] + 真实落盘构造）。
  ///
  /// 之所以留这个口子：`runLinkTest` 的「防重入」必须能被单测断言
  /// （第二次调用不能清掉第一轮的进度、不能把「在跑」标成「没跑」），
  /// 而真跑一轮测速需要 xray 二进制 —— 不注入就永远验不了。
  AppState({XrayProc? xray, LinkTestRunner? runner})
      : xray = xray ?? XrayProc() {
    // onLog 走 pushLog：测试页的「测速日志」面板就是 state.logs，于是
    // 「建连/响应头/首字节」分项计时对用户和排障者都直接可见。
    linkTestRunner = runner ??
        LinkTestRunner(
          xray: this.xray,
          saver: LinkTestStore().save,
          onLog: pushLog,
        );
    // 注入 runner 的那条路上构造参数里的 onLog 不会执行，这里补接一次
    // （已有 sink 时 ensureLogSink 不会覆盖，尊重调用方显式注入的出口）。
    // 少了这一行，任何用 `AppState(runner: ...)` 的地方都会静默丢掉测速日志，
    // 表现就是「测速日志面板一片空白」。
    linkTestRunner.ensureLogSink(pushLog);
  }

  AppSettings settings = AppSettings();
  final XrayProc xray;

  /// 链路测速编排器。
  late final LinkTestRunner linkTestRunner;

  List<Map<String, String>> rows = const [];
  Directory? lastRunDir;
  String? lastError;

  final List<String> logs = [];
  bool running = false;

  /// 抓取 / 远程执行是否在跑。
  ///
  /// 这两个流程原有的「进行中」标志是页面局部的 `_fetching` / `_running`，
  /// 用户一退回首页页面就被销毁，标志跟着没了 —— 首页无法显示「还在跑」。
  /// 提到 AppState 后，页面负责置位/复位，首页只读。
  bool fetching = false;
  bool remoteRunning = false;

  /// 是否正在推送到 GitHub。
  ///
  /// 推送是**唯一会改动远端、且不可回滚**的动作，而它的「进行中」原来只是
  /// `publish_page.dart` 里的局部 `_busy`：用户一按返回，页面销毁，标志没了，
  /// 首页零反馈、日志里一行都没有。提到 AppState 后页面负责置位，首页只读。
  bool pushing = false;

  /// 页面置位推送态（幂等：同值不通知）。
  void setPushing(bool v) {
    if (pushing == v) return;
    pushing = v;
    _notify();
  }

  int progressCur = 0;
  int progressTotal = 0;
  String progressStage = '';

  bool booting = true;
  String binStatus = '';

  /// 当前三阶段运行的取消令牌（null = 没有在跑）。
  ///
  /// 每轮新建：令牌一旦 cancelled 就永久置位，复用会让下一轮刚起进程就被杀掉。
  PipelineCancelToken? _runToken;

  // --- 链路测速（T03） -------------------------------------------------------

  /// 测速进度结果（UI 只读）。
  List<LinkTestResult> linkResults = const [];

  /// 当前阶段文字（「准备中 / 延迟探测 / 速度探测 / 完成 / 已取消」）。
  String linkStage = '';

  /// 是否正在测速。**不要复用它判断「有没有代理」**：代理的唯一真相是
  /// `xray.mode`（`xray.running` 只在 `mode == line` 时为真）。UI 判「测速中」
  /// 请用 `linkTestRunning || xray.mode == XrayMode.batch`。
  bool linkTestRunning = false;

  /// 测速失败的可读原因（null = 没有错误）。
  String? linkTestError;

  /// 链路测速的轮次令牌（每次 [runLinkTest] 自增，见 [_isCurrentLinkRun]）。
  int _linkRunToken = 0;

  /// R12 预留：为什么代理被停了（一次性、读取即消费）。
  ///
  /// **A 方案下不写值**，只为 B/C 方案预留接口。
  /// 禁止用它参与任何判定——代理是否可用只看 `xray.mode`。
  String? proxyStopReason;

  /// 「代理刚被测速停掉」的一次性提示（内部存储，只经 [takeProxyStopNotice] 读取）。
  String? _proxyStopNotice;

  /// 取走提示（**one-shot：读取即置空**）。
  ///
  /// 为什么必须一次性：T04 需要在用户切到「获取数据」时提示「测速已停止代理线路」。
  /// 用持久 bool 存「谁停的代理」会与 `xray.mode` 形成两份事实副本，
  /// 用户改链接/杀进程重进后会永久僵死为 true（两份事实副本必然打架）。
  /// 读完即清 → 提示只出现一次，且永远不会与真实状态打架。
  String? takeProxyStopNotice() {
    final notice = _proxyStopNotice;
    _proxyStopNotice = null;
    return notice;
  }

  /// 仅供单测：直接置位提示，用于验证「读取即消费」不会僵死。
  ///
  /// 生产代码里只有 [runLinkTest] 会写这个字段；加这个方法是为了让 one-shot
  /// 语义有可执行的断言（否则只能靠读代码，等于没验）。
  void debugSetProxyStopNoticeForTest(String? value) {
    _proxyStopNotice = value;
  }

  /// 可用条数。
  int get linkOkCount => linkResults.where((r) => r.ok).length;

  /// 把一条历史测速记录载回当前结果（记录页点进去看/推送用）。
  ///
  /// 只填展示用状态、**不动 runner**：这不是一次新的测速，没有进程要起。
  /// 阶段文字写明「历史记录」，避免用户把它当成刚跑完的结果。
  void loadLinkRun(LinkTestRun run) {
    linkResults = run.results;
    linkStage = '历史记录';
    linkTestError = null;
    _notify();
  }

  /// 最快速度（MiB/s）。
  double get linkFastest {
    var best = 0.0;
    for (final r in linkResults) {
      final speed = r.speedMib ?? 0;
      if (r.hasSpeed && speed > best) best = speed;
    }
    return best;
  }

  // --- 完成信号 -------------------------------------------------------------

  /// 最近一次成功完成的动作，形如 `'抓取完成 · 42 条候选'`。
  ///
  /// 为什么需要它：界面已经去掉全部转场与进度动画，用户点完按钮后屏幕是静止的
  /// —— 没有动画就没有「它在动 / 它结束了」的感知，唯一还能用的信号是**文字
  /// 变化**。而各页面自己维护一份「上次结果」既重复、又容易与真实状态脱节，
  /// 所以统一由这里给出，页面只负责显示。
  ///
  /// null = 本次会话还没有任何动作成功完成过。
  String? get lastDoneLabel => _lastDoneLabel;
  String? _lastDoneLabel;

  /// 记录一次「动作成功完成」。
  ///
  /// 供编排写在页面里的流程（例如推送 GitHub）复用，免得每个页面各造一套完成
  /// 提示。内部同样走通知节流，不会额外多刷一帧。
  void markDone(String label) => _setDone(label);

  void _setDone(String label) {
    _lastDoneLabel = label;
    // 走已有节流：完成信号往往紧跟着最后一次日志/进度通知，
    // 这里再直接 notifyListeners() 就是白白多触发一次全量 rebuild。
    _notifySoon();
  }

  Future<void> boot() async {
    // 启动是「必须成功」的路径：任何一步抛异常都不能让 App 停在半初始化状态
    // （过去没有 try/catch，SharedPreferences 异常会让 booting 永远是 true，
    // 界面上没有任何提示，用户只看到「设置没生效」）。
    try {
      settings = await AppSettings.load();
    } catch (e) {
      lastError = '读取设置失败：$e（已使用默认值）';
      pushLog('✗ 读取设置失败：$e');
    } finally {
      // 设置里配的两个端点要真正生效：runner 是构造期建的（那时还没读盘），
      // 所以只能在读完设置之后把地址灌进去。为空串时 runner 自己回落默认值。
      _applyLinkTestUrls();
      booting = false;
      _notify();
    }
    unawaited(_warmBinaries());
    unawaited(_loadProxyIps());
  }

  // --- proxyip 文件（与原版一致：cytest/xray/proxyip.csv） -------------------

  /// proxyip 列表文件的路径。与抓取/推送侧的 `xray/proxyip.csv`
  /// （`filesDir/xray/proxyip.csv`）保持同一相对位置，两端可互换。
  Future<File> _proxyIpFile() async {
    final dir = await Paths.xray();
    return File('${dir.path}/proxyip.csv');
  }

  /// proxyip 使用状态文件的路径（对应原版 `proxyip-state.json`）。
  Future<File> _proxyIpStateFile() async {
    final dir = await Paths.xray();
    return File('${dir.path}/proxyip-state.json');
  }

  /// 每个 proxyip 的成功/失败统计 + 上次成功的那个。
  ///
  /// 只用于排序（哪条先试），不做排行榜 UI。
  ProxyIpState proxyIpState = const ProxyIpState();

  /// 按「失败少 → 最近成功 → 上次成功的优先」排好序的 proxyip 列表。
  List<ProxyIp> get orderedProxyPool => orderProxyIps(proxyPool, proxyIpState);

  /// 记一次 proxyip 的使用结果并落盘。
  ///
  /// [item] 为 null 表示这次没用 proxyip（链接原样），不记账。
  Future<void> recordProxyResult(ProxyIp? item, bool ok) async {
    if (item == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    proxyIpState = ok
        ? proxyIpState.recordSuccess(item.key, nowMs: now)
        : proxyIpState.recordFailure(item.key, nowMs: now);
    _notify();
    try {
      final file = await _proxyIpStateFile();
      await file.writeAsString(proxyIpState.encode(), flush: true);
    } catch (e) {
      pushLog('保存 proxyip 状态失败：$e');
    }
  }

  /// 启动时载入 proxyip.csv。
  ///
  /// **只在用户还没在设置里手输过时载入**：设置里的列表是显式编辑的，
  /// 被文件悄悄覆盖会让人以为「我改的怎么没了」。
  Future<void> _loadProxyIps() async {
    try {
      // 使用状态独立于列表：它决定「哪条先试」，没有列表也不影响
      final stateFile = await _proxyIpStateFile();
      if (await stateFile.exists()) {
        proxyIpState = ProxyIpState.decode(await stateFile.readAsString());
      }
      if (settings.proxyIps.isNotEmpty) return;
      final file = await _proxyIpFile();
      if (!await file.exists()) return;
      final parsed = parseProxyIpCsv(await file.readAsString());
      if (parsed.isEmpty) return;
      settings.proxyIps = parsed.map((item) => item.key).toList();
      _notify();
      pushLog('已从 proxyip.csv 载入 ${parsed.length} 条');
    } catch (e) {
      pushLog('读取 proxyip.csv 失败：$e');
    }
  }

  /// 导入 proxyip 文本（4 列 CSV 或每行 `ip:port`）。返回导入条数。
  ///
  /// 解析规则见 `lib/data/proxy_ip_csv.dart`：坏行跳过、按 `ip:port` 去重。
  Future<int> importProxyIps(String text) async {
    final parsed = parseProxyIpCsv(text);
    if (parsed.isEmpty) {
      throw Exception(
        '没有解析出任何 proxyip（支持 CSV 的「IP,Port,...」或每行一个 ip:port）',
      );
    }
    final file = await _proxyIpFile();
    await file.writeAsString(toProxyIpCsv(parsed), flush: true);
    settings.proxyIps = parsed.map((item) => item.key).toList();
    await saveSettings();
    pushLog('已导入 ${parsed.length} 条 proxyip');
    return parsed.length;
  }

  /// 清空 proxyip：删文件 + 清内存 + 落设置（对应原版 `ProxyIpRepository.clear()`）。
  Future<void> clearProxyIps() async {
    try {
      final file = await _proxyIpFile();
      if (await file.exists()) await file.delete();
    } catch (e) {
      pushLog('删除 proxyip.csv 失败：$e');
    }
    settings.proxyIps = const [];
    await saveSettings();
    pushLog('已清空 proxyip 列表');
  }

  /// 预释放二进制，避免第一次测试时卡几秒。
  Future<void> _warmBinaries() async {
    try {
      await Bins.path('pipeline');
      binStatus = '引擎就绪';
    } catch (e) {
      binStatus = '引擎异常：$e';
    }
    _notify();
  }

  Future<void> saveSettings() async {
    await settings.save();
    // 保存后立刻换端点：下一轮测速就该用新地址，不必等重启。
    _applyLinkTestUrls();
    _notify();
  }

  /// 直接在内存里改过 [settings] 之后，通知 UI 重绘。
  ///
  /// 为什么需要它：设置页保存失败时要把乐观写入**回滚**（内存与磁盘保持一致），
  /// 回滚本身不落盘、也没有 `notifyListeners` 的时机；少了这一次通知，摘要行
  /// 会继续显示「已经存上」的新值，用户就被骗了。只通知、不写盘、不换端点
  /// —— 它不能替代 [saveSettings]。
  void notifySettingsChanged() => _notify();

  /// 把设置里的「延迟/速度测试地址」灌进测速 runner。
  ///
  /// 两个地址是**两条口径**（延迟 = 小端点、速度 = 大文件），必须分开灌；
  /// 合成一个字段就是「延迟读数和 v2rayN 不可比」的老 bug。
  void _applyLinkTestUrls() {
    linkTestRunner.configureUrls(
      speedUrl: settings.speedUrl,
      latencyUrl: settings.latencyUrl,
    );
  }

  void pushLog(String line) {
    _diagSw
      ..reset()
      ..start();
    logs.add(line);
    if (logs.length > 2000) {
      logs.removeRange(0, logs.length - 2000);
    }
    _notifySoon();
  }

  /// UI 通知节流。
  ///
  /// 三阶段跑起来后引擎每秒能吐上百行日志，每行一次 `notifyListeners()` 会让
  /// 整个 App（首页 + 测试页 + 日志面板）全量 rebuild：实测 800 行日志能在
  /// 1.8s 内只渲染出 **1 帧**（raster 956ms），用户看到的就是「卡死 + CPU 高」。
  /// 这里把日志与进度合并成 ~10Hz / ~16Hz 的通知，帧率恢复到正常水平。
  ///
  /// `flutter test` 下不节流：测试是同步断言的，延迟通知会让用例变成时序赌博。
  static final bool _coalesce = Platform.environment['FLUTTER_TEST'] != 'true';

  Timer? _notifyTimer;

  /// 诊断计数（性能排查用）。
  int notifyCount = 0;

  /// 诊断：通知派发与日志入队各自耗掉多少微秒。
  int usInNotify = 0;
  int usInPushLog = 0;
  final Stopwatch _diagSw = Stopwatch();

  /// 诊断开关：置真后所有「合并通知」直接丢弃（探针用来区分
  /// 「UI 刷新太贵」与「别的什么在吃 CPU」）。正常运行时永远为假。
  bool suppressUiNotifications = false;

  /// 是否已 dispose。
  ///
  /// 必须有这个闸门：[dispose] 里的清理是异步的（停 xray、取消测速），
  /// 而 runner 的迟到回调仍会走 [pushLog] → [_notifySoon]。没有闸门时那一次
  /// `notifyListeners()` 会打在已 dispose 的 ChangeNotifier 上 —— debug 下
  /// 直接抛「A ChangeNotifier was used after being disposed」，测试里就是红的。
  bool _disposed = false;

  /// 唯一的安全通知入口：已 dispose 后一律丢弃。
  ///
  /// 以前 `notifyListeners()` 有 20 多处直接调用，而闸门只装在 [_notifySoon] 与
  /// [flushNotifications] 上 —— `boot()` 里那两条 fire-and-forget
  /// （`_warmBinaries` / `_loadProxyIps`）迟到回来时仍会打在已 dispose 的
  /// ChangeNotifier 上，debug 下抛「used after being disposed」。统一走这里，
  /// 闸门才算真的关上，而不是关了一半。
  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  void _notifySoon([
    Duration delay = const Duration(milliseconds: 1000),
  ]) {
    if (_disposed || suppressUiNotifications) return;
    if (!_coalesce) {
      _notify();
      return;
    }
    _notifyTimer ??= Timer(delay, () {
      _notifyTimer = null;
      notifyCount++;
      _diagSw
        ..reset()
        ..start();
      _notify();
      _diagSw.stop();
      usInNotify += _diagSw.elapsedMicroseconds;
    });
  }

  /// 立刻把攒下的通知发出去（一轮跑完、或需要马上看到结果时调用）。
  void flushNotifications() {
    final t = _notifyTimer;
    if (t == null) return;
    t.cancel();
    _notifyTimer = null;
    if (_disposed) return;
    _notify();
  }

  /// 进度变化的通知入口（供测试探针/页面复用）。进度比日志更「值钱」，16Hz。
  void notifyProgress() => _notifySoon(const Duration(milliseconds: 500));

  void clearLogs() {
    logs.clear();
    _notifySoon();
  }

  @override
  void dispose() {
    // 先置位再清理：清理是异步的，迟到回调必须从这一刻起就被挡住。
    _disposed = true;
    _notifyTimer?.cancel();
    _notifyTimer = null;
    // 停掉子进程与在途请求。dispose 是同步的，只能 fire-and-forget。
    //
    // 不清理的后果很具体：热重启或测试 teardown 之后 xray 进程仍在，继续占着
    // 20000 段的端口与一条到节点的连接；下一次启动 `freePort()` 探到的端口
    // 看着空闲、实际被旧进程占着，表现就是「刚退出再进来就报 xray 未能监听」。
    unawaited(_disposeResources());
    super.dispose();
  }

  /// [dispose] 的异步部分：取消测速、停 xray、释放 WebView2 环境。
  ///
  /// 全部吞异常：这些进程可能已经自行退出，清理失败不该在 dispose 路径上抛 ——
  /// `ChangeNotifier.dispose` 抛异常会变成框架错误，而那时已经没有 UI 可提示。
  Future<void> _disposeResources() async {
    try {
      await linkTestRunner.cancel();
    } catch (_) {
      // 测速已收尾，或取消过程中批量进程已退出
    }
    try {
      await xray.stop();
    } catch (_) {
      // xray 未启动，或已自行退出
    }
    try {
      disposeCensysWebViewEnvs();
    } catch (_) {
      // Windows 上没装 WebView2 运行时属正常降级路径，不该在这里炸
    }
  }

  Vless? get primaryLine {
    for (final link in settings.vlessLinks) {
      final v = Vless.tryParse(link);
      if (v != null) return v;
    }
    return null;
  }

  List<ProxyIp> get proxyPool => parseProxyCsv(settings.proxyIps.join('\n'));

  /// 用指定 proxyip 启动一条临时代理（null = 链接原样，不换回源 path）。
  ///
  /// 供抓取 / 推送 GitHub 短时调用；与已删除的「线路页手动启停」不同，
  /// 这个入口是工作流程内部使用的，调用方负责在用完后 [stopProxyLine]。
  Future<void> startProxyLine(ProxyIp? proxy) async {
    final v = primaryLine;
    if (v == null) throw Exception('先在「线路与代理」填一条 vless 链接');
    await xray.start(v, proxy: proxy);
    _notify();
  }

  Future<void> stopProxyLine() async {
    await xray.stop();
    _notify();
  }

  /// 本地测试。返回是否成功。
  ///
  /// [mode] 为 `latency`（只延迟）/ `speed`（只速度）/ `both`（延迟+速度），
  /// 由 [Pipeline.run] 映射到对应的 Go flag。
  Future<bool> runLocal({required String mode, required String input}) async {
    if (running) throw Exception('上一次测试还在进行');
    if (input.trim().isEmpty) throw Exception('先选择记录或导入抓取结果');

    final modeLabel = switch (mode) {
      'latency' => '延迟测试',
      'speed' => '速度测试',
      _ => '延迟 + 速度',
    };

    running = true;
    lastError = null;
    rows = const [];
    clearLogs();
    progressCur = 0;
    progressTotal = 0;
    progressStage = '准备中（$modeLabel）';
    pushLog('▶ 本地测试：$modeLabel');
    _notify();

    try {
      final token = PipelineCancelToken();
      _runToken = token;
      final out = await Pipeline.run(
        mode: mode,
        input: input,
        settings: settings,
        onLine: pushLog,
        token: token,
        onProgress: (cur, total, stage) {
          progressCur = cur;
          progressTotal = total;
          progressStage = stage;
          // 与日志同一套节流：这里原来每行一次 notifyListeners()，
          // 是「跑测试时 CPU 高」的第二个来源。
          _notifySoon(const Duration(milliseconds: 500));
        },
      );
      rows = out.rows;
      lastRunDir = out.dir;
      _setDone('本地测试完成 · ${out.usable} 条可用 / 共 ${out.total} 条');
      return true;
    } catch (e) {
      lastError = e.toString();
      pushLog('✗ $e');
      return false;
    } finally {
      _runToken = null;
      running = false;
      flushNotifications();
    }
  }

  Future<void> cancel() async {
    // 三阶段取消：必须走 Process 句柄 kill。旧实现按进程名匹配去杀，
    // 匹配不到真实可执行文件（nativeLibraryDir/libpipeline.so），
    // 是彻底的空操作 —— 用户以为取消了，进程还在跑（取消链路三段）。
    final token = _runToken;
    if (token == null) {
      pushLog('没有正在运行的三阶段测试');
      return;
    }
    pushLog('正在取消…');
    await token.cancel();
    pushLog('已取消');
  }

  /// 跑一次链路测速。返回是否成功（失败原因在 [linkTestError]）。
  ///
  /// 与三阶段本地测试互斥：两者都会重压 CPU/网络，同时跑测出来的数没意义。
  Future<bool> runLinkTest(
    List<String> links, {
    LinkTestMode mode = LinkTestMode.auto,
  }) async {
    // 防重入必须在**任何状态改写之前**：否则第二次调用会先把 linkResults 清空
    // （抹掉第一轮进度），再被 runner 抛「上一次测速还在进行」，最后 finally 把
    // linkTestRunning 置 false —— 第一轮还在跑，UI 却以为没在跑。
    // 判据用 runner 自己的运行态（唯一真相），不看 linkTestRunning 这个副本。
    //
    // `cancelled` 要一起看：取消是异步收尾的（关 HttpClient / 停进程），
    // 收尾期间 runner.running 仍为 true。若这里照旧拒绝，用户「取消 → 立刻开始」
    // 就会看到「测速进行中，请先停止测速」——runner 那边其实能等上一轮收尾，
    // 两层判据必须一致，否则永远开不出第二轮。
    if (linkTestRunner.running && !linkTestRunner.cancelled) {
      linkTestError = '测速进行中，请先停止测速';
      _notify();
      return false;
    }
    if (running) {
      linkTestError = '三阶段测试进行中，请先等待完成';
      _notify();
      return false;
    }
    // 轮次令牌：这一轮从此刻起独占 linkResults / linkStage / linkTestRunning。
    //
    // 为什么必须有：取消后立刻再开一轮时，**上一轮** `await runner.run(...)` 的
    // 续体会比新一轮启动更晚恢复执行（runner 侧新一轮的续体先跑，它会把
    // `_cancelled` 重置为 false）。上一轮照着旧结果写副本状态，就会把
    // 「第二轮正在跑」踩成「完成 + 第一轮的已取消结果」，`finally` 还会把
    // `linkTestRunning` 拉成 false。runner 内部的 `_epoch` 管不到 AppState
    // 这份副本，只能在这里自己判。
    final token = ++_linkRunToken;
    linkTestRunning = true;
    linkTestError = null;
    linkResults = const [];
    linkStage = '准备中';
    _notify();

    try {
      final run = await linkTestRunner.run(
        links,
        mode: mode,
        onProgress: (results, stage) {
          // 陈旧轮次不许再刷 UI；已 dispose 的更不许 —— dispose 里会
          // `runner.cancel()`，取消收尾时这一路回调仍会到，打在已销毁的
          // ChangeNotifier 上就是「used after being disposed」。
          if (_disposed || !_isCurrentLinkRun(token)) return;
          linkResults = results;
          linkStage = stage;
          _notify();
        },
      );
      // 陈旧轮次到这里说明已被新一轮接管：**一个字段都不许再碰**，
      // 也不返回 false —— 那会让 UI 弹出属于新一轮的 linkTestError。
      if (!_isCurrentLinkRun(token)) return true;
      linkResults = run.results;
      linkStage = linkTestRunner.cancelled ? '已取消' : '完成';
      _setDone(linkTestRunner.cancelled
          ? '链路测速已取消 · 已测 ${run.results.length} 条'
          : '链路测速完成 · ${run.results.where((r) => r.ok).length} 条可用');
      // 有失败就把 Xray 侧的最后几行原始输出带进日志：
      // 链路失败时 Dart 只能看到「TLS 握手失败 / 连接被重置」，
      // 真正原因（比如 splithttp: bad status code 403）只在 Xray stderr 里。
      final failed = run.results.where((r) => r.error != null).length;
      if (failed > 0) {
        final tail = xray.lastOutput
            .where((l) => l.trim().isNotEmpty)
            .toList(growable: false);
        final from = tail.length > 8 ? tail.length - 8 : 0;
        if (tail.isNotEmpty) pushLog('— Xray 输出（最后 ${tail.length - from} 行）—');
        for (var i = from; i < tail.length; i++) {
          pushLog('  ${tail[i]}');
        }
      }
      // K4：只提示、不自动恢复代理（R12 = A：代理是否恢复由用户下一次显式动作决定）
      if (linkTestRunner.stoppedUserProxy) {
        _proxyStopNotice = kProxyStoppedByTestMessage;
        pushLog(kProxyStoppedByTestMessage);
      }
      return true;
    } on LinkTestException catch (e) {
      if (!_isCurrentLinkRun(token)) return true;
      linkTestError = e.message;
      pushLog('✗ ${e.message}');
      return false;
    } on Object catch (e) {
      if (!_isCurrentLinkRun(token)) return true;
      linkTestError = e.toString();
      pushLog('✗ $e');
      return false;
    } finally {
      // 只有**当前**轮次才有资格把「没在跑」写回去；否则会把正在跑的新一轮
      // 标成空闲，UI 立刻放出「开始测试」按钮，用户点下去又是一次冲突。
      // 已 dispose 时同样不许通知（见 [_disposed]）。
      if (_isCurrentLinkRun(token) && !_disposed) {
        linkTestRunning = false;
        _notify();
      }
    }
  }

  /// 这一轮是否仍然「当前」（没被后续 runLinkTest 抢走）。
  ///
  /// 与 runner 内部的 `_epoch` 是同一套思路：跨层共享状态时，谁最后启动谁说了算，
  /// 先启动者的迟到回调一律作废。
  bool _isCurrentLinkRun(int token) => token == _linkRunToken;

  /// 取消测速：置位 → 关在途客户端 → 杀批量进程（三段由 runner 内部完成）。
  Future<void> cancelLinkTest() async {
    // 取令牌要**在 await 之前**：`runner.cancel()` 是异步收尾（关 HttpClient、
    // 停批量进程），这段时间用户完全可能已经点「开始」开出新一轮。若这里
    // 无条件写 `linkStage`，就会把新轮的「准备中/延迟探测」改回「已取消」，
    // 用户看到「已取消」但其实在测。这个错误下一帧会被 onProgress 自愈，
    // 所以不算致命，但既然 runLinkTest 已有令牌，这里没理由不跟着判。
    final token = _linkRunToken;
    final wasRunning = linkTestRunner.running;
    await linkTestRunner.cancel();
    // 已被新一轮接管 → 一个字段都别碰。
    if (!_isCurrentLinkRun(token)) return;
    // 什么都没在跑时 runner.cancel() 直接 return：此时不该凭空显示「已取消」。
    if (!wasRunning) return;
    // dispose 里也会走 runner.cancel()，那一次不该再通知。
    if (_disposed) return;
    linkStage = '已取消';
    _notify();
  }

  List<(String, String)> get usableTargets {
    final out = <(String, String)>[];
    for (final r in rows) {
      if ((r['Reason'] ?? '').isNotEmpty) continue;
      final ip = r['IP'] ?? '';
      final port = r['Port'] ?? '';
      if (ip.isEmpty || port.isEmpty) continue;
      out.add((ip, port));
    }
    return out;
  }

  int get usableCount => usableTargets.length;

  double get fastestSpeed {
    var best = 0.0;
    for (final r in rows) {
      if ((r['Reason'] ?? '').isNotEmpty) continue;
      final v = double.tryParse(r['Speed (MiB/s)'] ?? '') ?? 0;
      if (v > best) best = v;
    }
    return best;
  }

  int get averageLatency {
    final lats = rows
        .where((r) => (r['Reason'] ?? '').isEmpty)
        .map((r) => int.tryParse(r['Latency (ms)'] ?? '') ?? 0)
        .where((v) => v > 0)
        .toList();
    if (lats.isEmpty) return 0;
    return lats.reduce((a, b) => a + b) ~/ lats.length;
  }

  Future<void> loadRun(String id) async {
    final loaded = await Pipeline.readRunResult(id);
    if (loaded.isEmpty) throw Exception('该记录没有结果');
    rows = loaded;
    _notify();
  }

  /// 远程执行结果落盘，口径与本地 runs 一致（input.txt + result.csv），
  /// 只是目录在 `cytest/remote/`，记录页单独分组。
  ///
  /// 目录名带 ASN：与存档命名同一套约定，一眼看出这批是哪个网段的。
  Future<Directory> saveRemoteRun({
    required String input,
    required List<Map<String, String>> rows,
  }) async {
    final root = await Paths.remote();
    final asn = dominantAsn(input) ?? 'unknown';
    final stamp = stampForFile(DateTime.now());
    final dir = Directory('${root.path}/$asn-$stamp-remote');
    await dir.create(recursive: true);
    await File('${dir.path}/input.txt').writeAsString(input, flush: true);
    await File('${dir.path}/result.csv')
        .writeAsString(toCsv(rows), flush: true);
    final usable = rows.where((r) => (r['Reason'] ?? '').isEmpty).length;
    _setDone('远程测试完成 · $usable 条可用 / 共 ${rows.length} 条');
    return dir;
  }

  /// 载入一条远程结果到 [rows]（结果页直接可看）。
  Future<void> loadRemoteRun(String id) async {
    final text = await History.readCsv(id, remote: true);
    rows = await parseCsvAsync(text);
    _notify();
  }

  void setFetching(bool v) {
    if (fetching == v) return;
    fetching = v;
    _notify();
  }

  void setRemoteRunning(bool v) {
    if (remoteRunning == v) return;
    remoteRunning = v;
    _notify();
  }

  Future<void> saveArchive(String body) async {
    try {
      final path = await History.saveArchive(body);
      // 把落盘文件名写进日志：命名（ASN + 时间）是否生效，看这一行就够，
      // 不用去翻应用私有目录。
      final name = path.split(Platform.pathSeparator).last;
      pushLog('存档：$name');
      _setDone('抓取完成 · 已存档 $name');
    } catch (e) {
      // 存档失败不影响主流程，但要留下原因
      pushLog('存档失败：$e');
    }
  }
}
