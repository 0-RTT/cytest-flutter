/// 时间格式化的唯一来源。
///
/// 为什么必须集中：`two()` 曾在 5 处各写一份（history / pipeline / app_state /
/// history_page 各一处 + 本文件），其中 3 份的产物会直接进**目录名与文件名**
/// （`20261120-234712`）。各写一份时，任何一处多一个空格、少一个补零、或把
/// `-` 写成 `_`，`History._formatId` 就再也解析不出旧记录 —— 用户看到的是
/// 「升级后记录页空了」，而代码逐行看都完全正常，也没有任何一处会抛异常。
///
/// 收敛记录：`history_page._fmtTime` 是最后一个散落副本（它产物只用于列表展示，
/// 不进路径，所以当初没被一起改），现在也走 [dateTimeMinute]。
/// 当前全仓 `padLeft(2` 只应命中本文件 —— 再出现第二处就是又长出一份。
///
/// 所以凡是「产物会进路径」的格式化，必须走本文件；展示用的也放这里，
/// 避免下一个人再复制一份。
library;

/// 两位补零。日期时间拼接的最小单元。
String two(int v) => v.toString().padLeft(2, '0');

/// 文件名 / 目录名用的紧凑时间戳：`20261120-234712`。
///
/// **这是持久化契约，不是展示格式**：`Paths.runs()` 的目录名、
/// `Paths.remote()` 的目录名、Censys 存档文件名都用它，
/// `History._formatId` 反过来按这个形状解析。改动它等于让所有旧记录消失。
String stampForFile(DateTime t) => '${t.year}${two(t.month)}${two(t.day)}-'
    '${two(t.hour)}${two(t.minute)}${two(t.second)}';

/// `yyyy-MM-dd HH:mm`（记录页展示用，不进文件名）。
///
/// 与 [stampForFile] 的区别只在可读性：这里带分隔符、省掉秒 ——
/// 记录列表一行放不下更长的字符串，而同一分钟内的两条记录靠秒区分意义不大。
String dateTimeMinute(DateTime t) =>
    '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
