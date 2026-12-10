import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/paths.dart';

/// SSH 主机指纹的 TOFU（Trust On First Use）存储。
///
/// 为什么必须有它：dartssh2 的 `SSHClient` 在不传 `onVerifyHostKey` 时，
/// `ssh_transport.dart:1321-1323` 走的是 `onVerifyHostKey != null ? … : true`
/// —— 也就是**接受任意主机密钥**。后果是任何能拦到 TCP 的一方（公共 WiFi、
/// 被投毒的 VLESS 出口）都能冒充服务器，拿到 root 口令与私钥认证。
///
/// 语义：首次见到某 host:port 就记下指纹并放行（用户此刻没有别的判断依据）；
/// 之后再连必须逐字节一致，不一致直接拒绝。
///
/// 存储位置用 `Paths.root()`（应用私有目录），不是 shared_preferences：
/// 指纹属于「连接凭据」而不是「用户配置」，不该混进设置页那份 JSON 里，
/// 也不该被 `AppSettings.toJson()` 带进备份。
class KnownHosts {
  KnownHosts._();

  static const _fileName = 'known_hosts.json';

  /// 指纹在日志里只显示前若干位：完整 base64 有 44 字符，刷屏且无必要。
  static const _displayChars = 16;

  /// [storeDir] 只给测试用：单测里 `Paths.root()` 会走 path_provider 插件，
  /// 在纯 Dart 环境下抛 MissingPluginException。留一个显式注入点，好过在
  /// 生产代码里挂一个可变的 static 覆盖（那种写法测试之间会互相污染）。
  static Future<File> _file([Directory? storeDir]) async {
    final root = storeDir ?? await Paths.root();
    return File('${root.path}/$_fileName');
  }

  static String _short(String s) =>
      s.length <= _displayChars ? s : s.substring(0, _displayChars);

  /// 读整份记录。文件不存在 / 空文件 / 非对象 JSON 都按「没有记录」处理——
  /// 这三种情况等价于全新安装，不该阻断连接。
  static Future<Map<String, dynamic>> _read(File file) async {
    if (!await file.exists()) return <String, dynamic>{};
    final raw = await file.readAsString();
    if (raw.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return <String, dynamic>{};
    return decoded.map((k, v) => MapEntry(k.toString(), v));
  }

  /// 校验主机指纹。返回 true 才允许继续握手。
  ///
  /// 任何异常路径一律返回 false：这是唯一挡住 MITM 的闸门，宁可连不上，
  /// 也不能在「读不到记录」时默认放行——那等于把 TOFU 退化成「什么都不校验」。
  static Future<bool> verify({
    required String host,
    required int port,
    required String type,
    required Uint8List fingerprint,
    required void Function(String line) onLine,
    Directory? storeDir,
  }) async {
    final fp = base64.encode(fingerprint);
    final key = '$host:$port';

    late final File file;
    late final Map<String, dynamic> store;
    try {
      file = await _file(storeDir);
      store = await _read(file);
    } catch (e) {
      onLine('无法读取 known_hosts.json（$e），为安全起见拒绝连接');
      return false;
    }

    final known = store[key];

    // 首次见到这台主机：记录并放行。
    if (known == null) {
      store[key] = <String, dynamic>{'type': type, 'fp': fp};
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(store),
          flush: true,
        );
      } catch (e) {
        // 写不进去就不能放行：这次连上了，下次又会重新 TOFU，
        // 指纹固定形同虚设。明确失败比假装成功安全。
        onLine('主机指纹写入 known_hosts.json 失败（$e），为安全起见拒绝连接');
        return false;
      }
      onLine('已记录主机指纹（TOFU）：$type ${_short(fp)}…');
      return true;
    }

    if (known is Map) {
      final knownType = known['type']?.toString() ?? '';
      final knownFp = known['fp']?.toString() ?? '';
      // 类型与指纹都必须一致：只比指纹的话，服务器换用另一种算法后
      // 指纹变了却仍可能被当成同一台主机（反之亦然）。
      if (knownType == type && knownFp == fp) return true;
      onLine('主机指纹不匹配！可能是中间人攻击。'
          '若确认服务器重装过，请到「设置 → 远程执行 → 重置已信任主机指纹」重置后重试'
          '（记录：$knownType ${_short(knownFp)}…，本次：$type ${_short(fp)}…）'
          '；记录文件：${file.path}'
          '（Windows 上也可直接删该文件；Android 上它在应用私有目录，'
          '手工删除只能走系统设置的「清除应用数据」，'
          '那会同时清掉已保存的 GitHub token、服务器密码与全部设置 —— 所以请优先用上面那个入口）');
      return false;
    }

    // 记录结构坏掉（手工编辑过 / 旧版本格式）：不能当成"没记录"重新 TOFU，
    // 否则篡改这个文件就等于绕过校验。要求用户显式重置。
    // 文案与上面「指纹不匹配」保持同一形态：先给可执行的入口，再给文件路径兜底。
    onLine('known_hosts.json 中 $key 的记录格式损坏，为安全起见拒绝连接。'
        '请到「设置 → 远程执行 → 重置已信任主机指纹」重置后重试'
        '；记录文件：${file.path}');
    return false;
  }

  /// 清空记录。给「用户确认服务器重装过」这条路径和测试用。
  static Future<void> reset([Directory? storeDir]) async {
    final file = await _file(storeDir);
    if (await file.exists()) await file.delete();
  }
}
