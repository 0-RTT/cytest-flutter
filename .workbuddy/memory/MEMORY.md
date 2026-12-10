# cytest-flutter · 作业记忆

> 只记「怎么干活」与坑。实现细节看 `docs/ARCHITECTURE.md`。

仓库 `D:\cytest-flutter`。`engine/pipeline.go` 是上游 Go 引擎副本。

## 1. 发布

```bash
source toolchain.sh
git add -A && git commit -m "..."
git -c http.proxy=socks5h://127.0.0.1:10808 push origin main
git tag -a v1.0.NN && git -c http.proxy=socks5h://127.0.0.1:10808 push origin v1.0.NN
```

- **单一版本源 = pubspec 的 `version: x.y.z+n`**；CI 从它取 name/number 并断言与 tag 一致。改版本只改这一行。
- CI 只监听 `v*` tag；一个 tag 出 APK + Windows 安装包 + zip。push main 只跑闸门。
- 基线 v1.0.85：APK 27.83 / 安装包 24.38 / zip 33.24 MiB。
- 推送前必跑 `tool/precheck.sh`（版本源→format→analyze→test→覆盖率 65%→备份策略）；tag 后必须等 CI success 才收尾。
- 查 CI 用 `curl --ssl-no-revoke --socks5-hostname 127.0.0.1:10808`；**job 日志要 PAT**（未认证 403），token 在 `git remote` URL 里。

## 2. 工作方式（用户要求）

- 小 bug：改 → 只对改动文件 analyze → 提交 → 推 CI。不建团队、不跑全量、不冻结 md5。
- 数据会丢/并发/持久化/删除，才额外加独立验证。
- 用户原话没提的需求不加。禁止两个 agent 并行改同一批文件。
- 验收：无命令不算通过、断言机器可判、成败都留证。

## 3. 环境

- 工具链 `C:\cytest-toolchain`（`source toolchain.sh`）。`FLUTTER_STORAGE_BASE_URL` 必须 flutter-io.cn；JDK 用 Android Studio JBR 21。
- AGP 9.3.1 + Gradle 9.5.0 + Kotlin 2.4.20 + compileSdk 37 / Dart 3.14。
- `flutter_inappwebview 6.1.5` 不兼容 AGP 9 → vendor 到 `packages/`。
- 原生二进制走 `jniLibs/arm64-v8a/lib*.so` + `useLegacyPackaging=true`；CI 里 xray 要 `unzip -d /tmp` 再 mv。
- **`INTERNET` 必须写在 `src/main/AndroidManifest.xml`**；缺了报「xray 未能在 8 秒内监听」，极误导。
- Windows：VS 生成工具 2022 + `C:\cytest-toolchain\bin\nuget.exe` 必须在 PATH。

## 4. 门禁（v1.0.85 建，别改坏）

- **合并清单根目录是 `build/app/intermediates`**（buildDir 重定向到 `<repo>/build/<module>`）；不能用 `*merged*`（AGP 9 出 `packaged_manifests`），用 `*release*`。
- 签名断言钉死 `EXPECTED_SHA256=3e99c62a…84a5a2`（keytool 实测），**轮换后必须同步改**。
- apksigner 前缀随版本变：v37 是 `V2 Signer: certificate SHA-256 digest:`，老版 `Signer #1`。只匹配 `.*certificate SHA-256 digest:`。
- jks 有**两处反忽略**（根 .gitignore 与 android/.gitignore），finalize 必须都清 + `check-ignore -q` 自证。
- `check-ignore -q` 才是「是否被忽略」（0=被忽略）；`-v` 是「是否有 pattern 命中」，用它判绿会恒绿。对已跟踪文件恒返回 1 → 配 `--no-index` 才能提前预验。

## 5. UI 铁律

- Scaffold body 包 `SafeArea(top: false)`；M3 压 IconButton 必须 `style: ButtonStyle`。
- 长跑页日志统一 `LogPanel`，不塞进滚动列表。**常驻动画先算帧成本**（本机虚拟显卡，软光栅一帧 30~300ms）。
- WebView 必须真实可见；弹层 controller 由弹层自己持有。

## 6. 容易改坏

| 位置 | 约束 |
|---|---|
| `link_test.dart` | `reopen()` 必须在 await 上一轮收尾之后 |
| `link_probe.dart` | 「预热 + 计时」两段 |
| 候选端点切换 | 首轮 8s / 重试 5s；读 `failureKind`，不比文案 |
| `settings_page.dart` | 只写脏字段；写盘+自检通过才推进快照 |
| `pipeline.dart` | **不写 `httpProxy`**；字段表唯一来源 `toEngineJson()` |
| 三阶段延迟 | 纯 TCP 握手 |

## 7. 踩坑

- Kotlin DSL 里 `java.util.Properties()` 报 Unresolved reference 'util' → 顶部 `import java.util.Properties`；`load` 双重重载，`use{}` 要标注 `java.io.InputStream`。
- **windows-latest（2026-12 起）bash 无 unzip**，flutter-action 解包 exit 127；Git usr/bin 也没有 → `choco install unzip`。
- golden 测试要入库、**只跳过像素比对不跳过用例**（`skip:` 会让用例在 CI 不执行 → 覆盖率口径错配）；`setUpAll` 加载中文字体在 Linux 会硬失败。
- `dart format`（3.14 新格式化器）一次性改 43 文件；format 闸门与 CI 必须同版本。
- 覆盖率 awk 汇总遇重复 `SF:` 会双算。
- 只信报告会翻车：一律 grep/`git show` 复核。
- 本机「没网」先看 v2rayN 10808；`Platform.isWindows` 分派要排除测试进程（`FLUTTER_TEST`）。

## 8. 遗留

1. 签名轮换未执行（jks + 明文口令仍在库，门禁只 warning）：旧 key 发通知版 → rotate → secret 与 EXPECTED_SHA256 同批改 → finalize。
2. 设置「切走就丢」依赖 `AppLifecycleListener`，设置页常驻不 dispose → 必须真机验。
3. 测速真实读数、`path_provider` JNI、SmartScreen 本地无法验证（本机 Censys 出口被标记）。
4. 上帝对象拆分顺序：`LinkResultTable` → `ProxyIpStore` → `LogBus` → 最后 `ProbeScheduler`。
