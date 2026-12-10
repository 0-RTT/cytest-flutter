import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cytest/data/known_hosts.dart';
import 'package:flutter_test/flutter_test.dart';

/// 这是**安全闸门**的单测。
///
/// 为什么必须补：`KnownHosts.verify` 是 SSH 主机密钥校验的唯一实现，而它是
/// 纯文件 IO + 纯比较，本来最容易测。此前零覆盖 —— 也就是说「TOFU 到底拦不拦
/// 得住换指纹」从来没有被验证过，只有注释声称。
///
/// 所有用例都用临时目录（`storeDir` 注入），不碰 `Paths.root()`（那条路走
/// path_provider，纯 Dart 环境下抛 MissingPluginException）。
void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('known_hosts_test'));
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Uint8List fp(String seed) => Uint8List.fromList(utf8.encode(seed));

  Future<bool> verify(
    Uint8List fingerprint, {
    String host = '1.2.3.4',
    int port = 22,
    String type = 'ssh-ed25519',
    List<String>? log,
  }) {
    return KnownHosts.verify(
      host: host,
      port: port,
      type: type,
      fingerprint: fingerprint,
      onLine: (line) => log?.add(line),
      storeDir: tmp,
    );
  }

  File storeFile() => File('${tmp.path}/known_hosts.json');

  test('首次连接记录指纹并放行', () async {
    final log = <String>[];
    expect(await verify(fp('aaa'), log: log), isTrue);

    expect(storeFile().existsSync(), isTrue);
    final store = jsonDecode(storeFile().readAsStringSync()) as Map;
    expect(store['1.2.3.4:22'], isNotNull);
    expect((store['1.2.3.4:22'] as Map)['type'], 'ssh-ed25519');
    expect((store['1.2.3.4:22'] as Map)['fp'], base64.encode(fp('aaa')));
    // 日志里只展示指纹前缀，不打印完整 base64（44 字符会刷屏）
    expect(log.single, contains('已记录主机指纹'));
  });

  test('相同指纹再次连接放行', () async {
    expect(await verify(fp('aaa')), isTrue);
    expect(await verify(fp('aaa')), isTrue);
  });

  test('指纹变化必须拒绝（中间人 / 服务器重装）', () async {
    expect(await verify(fp('aaa')), isTrue);
    final log = <String>[];
    expect(await verify(fp('bbb'), log: log), isFalse);
    expect(log.single, contains('主机指纹不匹配'));
    // 拒绝路径不能再写文件：否则一次误连就把新指纹固化了
    final store = jsonDecode(storeFile().readAsStringSync()) as Map;
    expect((store['1.2.3.4:22'] as Map)['fp'], base64.encode(fp('aaa')));
  });

  test('算法类型变化也必须拒绝（同指纹不同 type 不算同一台）', () async {
    expect(await verify(fp('aaa')), isTrue);
    expect(await verify(fp('aaa'), type: 'ssh-rsa'), isFalse);
  });

  test('不同 host:port 各自独立记录', () async {
    expect(await verify(fp('aaa')), isTrue);
    expect(await verify(fp('bbb'), port: 2222), isTrue);
    expect(await verify(fp('ccc'), host: '5.6.7.8'), isTrue);
    final store = jsonDecode(storeFile().readAsStringSync()) as Map;
    expect(store.keys.toSet(), {'1.2.3.4:22', '1.2.3.4:2222', '5.6.7.8:22'});
  });

  test('记录损坏时拒绝，而不是重新 TOFU（否则改文件就绕过校验）', () async {
    storeFile().writeAsStringSync(jsonEncode({'1.2.3.4:22': 'not-a-map'}));
    final log = <String>[];
    expect(await verify(fp('aaa'), log: log), isFalse);
    expect(log.single, contains('格式损坏'));
  });

  test('空文件 / 非对象 JSON 按「没有记录」处理，不阻断连接', () async {
    storeFile().writeAsStringSync('');
    expect(await verify(fp('aaa')), isTrue);

    storeFile().writeAsStringSync('null');
    expect(await verify(fp('aaa')), isTrue);

    storeFile().writeAsStringSync('["x"]');
    expect(await verify(fp('aaa')), isTrue);
  });

  test('reset 之后可以重新 TOFU', () async {
    expect(await verify(fp('aaa')), isTrue);
    expect(await verify(fp('bbb')), isFalse);

    await KnownHosts.reset(tmp);
    expect(storeFile().existsSync(), isFalse);
    expect(await verify(fp('bbb')), isTrue);
  });

  test('reset 在文件不存在时静默返回（记录页删除按钮的语义）', () async {
    await KnownHosts.reset(tmp);
    expect(storeFile().existsSync(), isFalse);
  });
}
