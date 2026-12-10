# cytest-flutter · 作业记忆

> 只记「怎么干活」和「踩过的坑」。实现细节/口径/数据流看 `docs/ARCHITECTURE.md`；逐日细节看 `memory/YYYY-MM-DD.md`。

仓库 `D:\cytest-flutter`。`engine/pipeline.go` 是上游 Go 引擎副本，改动需同步上游。

## 1. 发布

```bash
source toolchain.sh
git add -A && git commit -m "..."
git -c http.proxy=socks5h://127.0.0.1:10808 push origin main
git tag -a v1.0.NN -m "..." && git -c http.proxy=socks5h://127.0.0.1:10808 push origin v1.0.NN
```

- **CI 只监听 `v*` tag**；push main 不出包。一个 tag 出 APK + Windows 安装包 + zip（`release` 依赖 `build`/`build-windows`）。
- 本机 v2rayN 只有 SOCKS 10808 → git 必须 `socks5h://`；curl 用 `--ssl-no-revoke --socks5-hostname`。
- 只验 Windows job：`workflow_dispatch`（`{"ref":"main"}`）。
- 基线 **v1.0.84**（APK 27.8 / 安装包 24.4 / zip 33.2 MiB）。
- 推送前必跑 `tool/precheck.sh`（= CI 同口径 `flutter analyze --no-fatal-infos`，**warning 也致命** + `flutter test`）；打完 tag 必须等 CI success 才收尾。

## 2. 工作方式（用户要求）

- 小 bug：直接改 → 只对改动文件 analyze → 提交 → 推 CI。不建团队、不跑全量、不冻结 md5。
- 数据会丢/并发/持久化/删除，才额外加独立验证。
- 用户原话没提到的需求不加，想加先问。
- 禁止两个 agent 并行改同一批文件（撞过一次）。
- 「冻结」= 前后各取 md5 且一致。验收：无命令不算通过、断言机器可判、成败都留证。

## 3. 环境与构建铁律

- 工具链在 `C:\cytest-toolchain`（不在仓库里，D 盘紧）：`source toolchain.sh` 后 flutter/dart/adb 可用。
- `FLUTTER_STORAGE_BASE_URL` 必须 flutter-io.cn。JDK 复用 Android Studio JBR 21。
- 版本组合：**AGP 9.3.1 + Gradle 9.5.0 + Kotlin 2.4.20 + compileSdk 37**（降版本行不通）。
- `.toolchain` 三处补丁：`platforms/android-37` 由 `android-37.0` 复制并改 `ApiLevel=37`；NDK `28.2.13676358` 手工改名；JAVA_HOME 指向 JBR。
- `flutter_inappwebview 6.1.5` 不兼容 AGP 9 → vendor 到 `packages/` + `dependency_overrides`。
- 原生二进制走 `jniLibs/arm64-v8a/lib*.so` + `useLegacyPackaging=true`；CI 里 xray 要 `unzip -d /tmp` 再 mv。
- **`INTERNET` 权限必须在 `src/main/AndroidManifest.xml`**；缺了报「xray 未能在 8 秒内监听」，极误导。
- Windows：VS 生成工具 2022 + `C:\cytest-toolchain\bin\nuget.exe`，build 前该目录必须在 PATH（否则 NUGET-NOTFOUND）。
- Windows 进 CI 三坑：`add_compile_definitions(_SILENCE_EXPERIMENTAL_COROUTINE_...)` 必须目录级且在 `generated_plugins.cmake` 之前；`shell: powershell` 步骤禁非 ASCII；打包用 `tool/zipdir.go`（`Compress-Archive` 用 `\` 分隔）。
- 安装包：`tool/cytest.iss`（UTF-8 BOM）+ 中文 isl，CI 固定下 6.7.4；`ISCC` 调用必须 `MSYS_NO_PATHCONV=1`。
- CI 缓存有效率：pub / Flutter SDK / xray / NDK 有效；**Gradle build-cache 0 命中已撤**。别拿单次构建时长归因。

## 4. UI 铁律

- Scaffold body 包 `SafeArea(top: false)`；有 bottomNavigationBar 时其 bottom padding 清零。
- M3 下压 `IconButton` 尺寸必须 `style: ButtonStyle(...)`（iconSize/padding 会被丢）。
- 长跑页日志统一 `LogPanel`（固定区 + Expanded），不塞进滚动 ListView 末尾。
- 弹层 `TextEditingController` 由弹层自己的 StatefulWidget 持有。
- WebView 必须真实可见（高度 0 或移出屏外会被销毁）。
- **任何常驻动画都要先算帧成本**：本机是虚拟显卡（软光栅一帧 30~300ms）。

## 5. 容易改坏的位置（改前读 ARCHITECTURE）

| 位置 | 约束 |
|---|---|
| `link_test.dart` 闸门 | `reopen()` 必须在 await 上一轮收尾之后 |
| `link_probe.dart` | 「预热 + 计时」两段，不能合成一次请求 |
| 候选端点切换 | 首轮 8s / 重试 5s；判定读 `failureKind`，不比文案 |
| `settings_page.dart` 保存 | 只写脏字段；写盘成功且自检通过才推进快照 |
| `pipeline.dart` config | **不写 `httpProxy`** |
| 三阶段延迟 | 纯 TCP 握手，不能改 HTTP 首字节 |

## 6. 踩坑

- 只信报告会翻车：一律 `git show HEAD:` 或 grep 复核。
- 抽样一次 md5 ≠ 终态。
- 十进制 vs MiB：38.5 MB = 36.75 MiB，同一个包。
- 本机「没网」先看 v2rayN 是否在监听 10808。
- `Uri.fragment` 不解码，要 `Uri.decodeComponent`。
- golden 预览图要 FontLoader 加载 msyh.ttc，别提交到 CI。
- 性能排查先确认测量路径真的包含目标页面（`CYTEST_PROBE_OPEN=test`）。
- `Platform.isWindows` 分派要排除测试进程（`FLUTTER_TEST`）。
- WebView2 `evaluateJavascript` 必须自带超时（4s），否则永不回调。
- 每个代理端口一个 userDataFolder（不能共用 `--proxy-server`）。

## 7. 已知遗留

1. 设置「切走就丢」依赖 `AppLifecycleListener`，`SettingsPage` 在 IndexedStack 常驻几乎不 dispose → 必须真机验。
2. 链路测速真实读数本地无外网，无法验证。
3. 慢节点（首字节 > 8s）会判失败并多试一轮。
4. 设置页逐键全页 `setState`，低端机性能未量化。
5. `_formKey` 未用于 validate；归一化规则在 `_readForm`/`_backfillNormalized` 各写一遍。
