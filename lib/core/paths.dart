import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 统一的数据目录：应用私有目录下的 cytest/，与 Android 端 filesDir 语义一致。
class Paths {
  Paths._();

  static Directory? _root;

  /// 清掉根目录缓存（**仅供测试**）。
  ///
  /// [_root] 是 static 缓存：一旦某条用例把它指向临时目录，之后所有用例都会
  /// 继续用那个目录 —— 表现为「单独跑绿、全量跑红」的随机失败，而且顺序一变
  /// 就换一条用例红，极难定位。
  /// 生产代码不需要调用：应用生命周期内根目录不会变。
  static void resetForTest() => _root = null;

  static Future<Directory> root() async {
    if (_root != null) return _root!;
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/cytest');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _root = dir;
    return dir;
  }

  static Future<Directory> runs() async =>
      _ensure('${(await root()).path}/runs');

  static Future<Directory> archive() async =>
      _ensure('${(await root()).path}/archive');

  /// 远程执行结果（`cytest/remote/<id>/`，结构与 runs 一致：input.txt + result.csv）。
  ///
  /// 单独一个目录：来源不同（服务器上跑出来的），记录页要单独分组，
  /// 混进 runs 会让人分不清是本地还是远端测的。
  static Future<Directory> remote() async =>
      _ensure('${(await root()).path}/remote');

  static Future<Directory> xray() async =>
      _ensure('${(await root()).path}/xray');

  static Future<Directory> bin() async => _ensure('${(await root()).path}/bin');

  /// 链路测速历史（`cytest/linktest/<ts>.json`，只保留最近 20 个）。
  ///
  /// 与 [runs] 分开：`runs` 是三阶段漏斗的运行记录，两者生命周期与
  /// 保留策略不同，混在一起 prune 会互相删。
  static Future<Directory> linktest() async =>
      _ensure('${(await root()).path}/linktest');

  static Future<Directory> _ensure(String path) async {
    final dir = Directory(path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }
}
