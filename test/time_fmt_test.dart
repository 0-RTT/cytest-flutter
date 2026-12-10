import 'package:cytest/core/time_fmt.dart';
import 'package:flutter_test/flutter_test.dart';

/// `stampForFile` 是**持久化契约**：`Paths.runs()` / `Paths.remote()` 的目录名
/// 与 Censys 存档文件名都用它，`History._formatId` 反过来按这个形状解析。
/// 改动它等于让所有旧记录从「记录页」消失，而且没有任何一处会抛异常 ——
/// 这正是必须用断言把形状钉死的原因。
void main() {
  test('two() 两位补零', () {
    expect(two(0), '00');
    expect(two(7), '07');
    expect(two(12), '12');
    expect(two(99), '99');
  });

  test('stampForFile 形状固定为 yyyyMMdd-HHmmss', () {
    expect(stampForFile(DateTime(2026, 1, 2, 3, 4, 5)), '20260102-030405');
    expect(stampForFile(DateTime(2026, 11, 20, 23, 47, 12)), '20261120-234712');
    // 秒必须补零：少一位会让旧记录解析不出来
    expect(stampForFile(DateTime(2026, 11, 20, 23, 47, 5)), '20261120-234705');
  });

  test('stampForFile 输出可被 History._formatId 的形状反解（长度与分隔位）', () {
    final s = stampForFile(DateTime(2026, 12, 31, 23, 59, 59));
    expect(s.length, 15);
    expect(s[8], '-');
    expect(RegExp(r'^\d{8}-\d{6}$').hasMatch(s), isTrue);
  });

  test('dateTimeMinute 是展示格式，不带秒', () {
    expect(
      dateTimeMinute(DateTime(2026, 1, 2, 3, 4, 5)),
      '2026-01-02 03:04',
    );
  });
}
