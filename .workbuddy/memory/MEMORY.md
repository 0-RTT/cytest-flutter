# cytest-flutter · 作业记忆

> 只记「怎么干活」和「踩过的坑」。实现细节看 `docs/ARCHITECTURE.md`，逐日细节看 `memory/YYYY-MM-DD.md`。

仓库 `D:\cytest-flutter`。`engine/pipeline.go` 是上游 Go 引擎副本。

## 1. 发布（每次都用）

```bash
source toolchain.sh
git add -A && git commit -m "..."
git -c http.proxy=socks5h://127.0.0.1:10808 push origin main
git tag -a v1.0.NN && git -c http.proxy=socks5h://127.0.0.1:10808 push origin v1.0.NN
```

- **单一版本源 = `pubspec.yaml` 的 `version: x.y.z+n`**；CI 从它取 name/number 并**断言与 tag 一致**（不一致直接红）。改版本只改这一行。
- **CI 只监听 `v*` tag**；一个 tag 出 APK + Windows 安装包 + 绿色版 zip。`push main` 只跑闸门（format/analyze/test/覆盖率/备份/轮换不变量），Windows job 跳过。
- 只验 Windows job：`workflow_dispatch`。
- 基线 **v1.0.85**：APK 27.83 MiB / 安装包 24.38 / zip 33.24。
- 推送前必跑 `tool/precheck.sh`（六段：版本源→format→analyze→test→覆盖率 65%→备份策略）。**打完 tag 必须等 CI success 才收尾**。
- 查 CI：`curl --ssl-no-revoke --socks5-hostname 127.0.0.1:10808`；**job 日志需要仓库 PAT**（未认证会 403 "Must have admin rights"），token 在 `git remote` URL 里。

## 2. 工作方式（用户要求）

- 小 bug：改 → 只对改动文件 analyze → 提交 → 推 CI。不建团队、不跑全量、不冻结 md5。
- 数据会丢/并发/持久化/删除，才额外加独立验证。
- 用户原话没提到的需求不加。禁止两个 agent 并行改同一批文件。
- 验收：无命令不算通过、断言机器可判、成败都留证、拿不到环境标「未验收」。

## 3. 环境与构建铁律

- 工具链在 `C:\cytest-toolchain`：`source toolchain.sh`。`FLUTTER_STORAGE_BASE_URL` 必须 flutter-io.cn；JDK 用 Android Studio JBR 21。
- 版本组合：AGP 9.3.1 + Gradle 9.5.0 + Kotlin 2.4.20 + compileSdk 37 / Dart 3.14。
- `flutter_inappwebview 6.1.5` 不兼容 AGP 9 → vendor 到 `packages/` + `dependency_overrides`。
- 原生二进制走 `jniLibs/arm64-v8a/lib*.so` + `useLegacyPackaging=true`；CI 里 xray 要 `unzip -d /tmp` 再 mv。
- **`INTERNET` 必须写在 `src/main/AndroidManifest.xml`**；缺了报「xray 未能在 8 秒内监听」，极误导。
- Windows 构建：VS 生成工具 2022 + `C:\cytest-toolchain\bin\nuget.exe`（build 前该目录必须在 PATH）。

## 4. 门禁与 CI（v1.0.85 新建，别改坏）

- **合并清单根目录是 `build/app/intermediates`**（`android/build.gradle.kts` 把 buildDir 重定向到 `<repo>/build/<module>`）；`android/app/build/` 根本不存在。不要用 `*merged*`（AGP 9 出的是 `packaged_manifests`），用 `*release*`。
- 签名断言钉死 `EXPECTED_SHA256=3e99c62a…84a5a2`（keytool 从仓库 jks 实测）。**轮换签名后必须同步改它**（脚本 checklist 第 5 条已提醒）。
- apksigner 输出前缀**随 build-tools 版本变**：v37 是 `V2 Signer: certificate SHA-256 digest:`，老版是 `Signer #1 …`。只匹配 `.*certificate SHA-256 digest:`。
- jks 有**两处反忽略规则**（根 `.gitignore` 与 `android/.gitignore`），`finalize` 必须都清并 `check-ignore -q` 自证，否则旧 key 被 `git add -A` 捡回。
- `git check-ignore`：`-q` 才是「是否被忽略」（0=被忽略），`-v` 是「是否有 pattern 命中」→ 拿 `-v` 判绿会恒绿。对已跟踪文件恒返回 1，所以要配 `--no-index` 才能提前预验。

## 5. UI 铁律

- Scaffold body 包 `SafeArea(top: false)`；有 bottomNavigationBar 时其 bottom padding 清零。
- M3 压 `IconButton` 尺寸必须 `style: ButtonStyle(...)`。
- 长跑页日志统一 `LogPanel`，不塞进滚动 ListView 末尾。**任何常驻动画都先算帧成本**（本机虚拟显卡，软光栅一帧 30~300ms）。
- WebView 必须真实可见。弹层 `TextEditingController` 由弹层自己持有。

## 6. 容易改坏的位置

| 位置 | 约束 |
|---|---|
| `link_test.dart` 闸门 | `reopen()` 必须在 await 上一轮收尾之后 |
| `link_probe.dart` | 「预热 + 计时」两段，不能合成一次请求 |
| 候选端点切换 | 首轮 8s / 重试 5s；判定读 `failureKind`，不比文案 |
| `settings_page.dart` 保存 | 只写脏字段；写盘成功且自检通过才推进快照 |
| `pipeline.dart` config | **不写 `httpProxy`**；字段表唯一来源 `AppSettings.toEngineJson()` |
| 三阶段延迟 | 纯 TCP 握手，不能改 HTTP 首字节 |

## 7. 踩坑

- Kotlin DSL 里 `java.util.Properties()` 报 Unresolved reference 'util'（`java` 是 Project 扩展）→ 必须顶部 `import java.util.Properties`；`Properties.load` 有双重重载，`use{}` 的 lambda 要标注 `java.io.InputStream`。
- **windows-latest 镜像 2026-12 起 bash 无 unzip**，flutter-action 解包 exit 127；Git usr/bin 也没有，靠 `choco install unzip`（pwsh 步骤）。
- golden 测试文件要入库、**只跳过像素比对不跳过用例**（`skip:` 会让 5 个渲染用例在 CI 不执行 → 覆盖率口径错配）；`setUpAll` 加载中文字体在 Linux 会硬失败，只在有基线时加载。
- `dart format`（Dart 3.14 新格式化器）一次性会改 43 个文件；format 闸门与 CI 必须同版本。
- 覆盖率 `awk` 汇总遇重复 `SF:` 会双算。
- 只信报告会翻车：一律 `git show HEAD:` 或 grep 复核。抽样一次 md5 ≠ 终态。
- 本机「没网」先看 v2rayN 是否在监听 10808。`Platform.isWindows` 分派要排除测试进程（`FLUTTER_TEST`）。
- WebView2 `evaluateJavascript` 必须自带超时（4s）；每个代理端口一个 userDataFolder。

## 8. 已知遗留

1. 签名轮换未执行（jks 与明文口令仍在仓库，门禁只 warning）；轮换顺序：旧 key 发通知版 → rotate → secret + EXPECTED_SHA256 同批改 → finalize。
2. 设置「切走就丢」依赖 `AppLifecycleListener`，`SettingsPage` 常驻几乎不 dispose → 必须真机验。
3. 链路测速真实读数、`path_provider` JNI 行为、SmartScreen 提示，本地无法验证（本机 Censys 出口被标记，抓取被挑战页拦）。
4. 设置页逐键全页 `setState`，低端机性能未量化。
5. `LinkTestRunner`/`AppState` 仍是上帝对象，拆分顺序：`LinkResultTable` → `ProxyIpStore` → `LogBus` → 最后碰 `ProbeScheduler`。
