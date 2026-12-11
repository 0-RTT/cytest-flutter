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
- 基线 v1.0.89：APK 27.8 MiB，**只含 arm64-v8a**（aapt2 badging 已如此声明）。**签名已于 2026-12-11 轮换**（新指纹 `54aa5e40…76ff6ec860`），
  与 v1.0.86 及更早版本**不能覆盖安装**，存量安装须卸载重装。
- 推送前必跑 `tool/precheck.sh`（版本源→format→analyze→test→覆盖率 65%→备份策略）；tag 后必须等 CI success 才收尾。

## 2. 工作方式（用户要求）

- 小 bug：改 → 只对改动文件 analyze → 提交 → 推 CI。不建团队、不跑全量、不冻结 md5。
- 用户原话没提的需求不加。禁止两个 agent 并行改同一批文件。
- 验收：无命令不算通过、断言机器可判、成败都留证。

## 3. 环境

- 工具链 `C:\cytest-toolchain`（`source toolchain.sh`；JDK 用 Android Studio JBR 21）。
- AGP 9.3.1 + Gradle 9.5.0 + Kotlin 2.4.20 + compileSdk 37 / Dart 3.14。
- `flutter_inappwebview 6.1.5` 不兼容 AGP 9 → vendor 到 `packages/`。
- 原生二进制走 `jniLibs/arm64-v8a/lib*.so` + `useLegacyPackaging=true`；CI 里 xray 要 `unzip -d /tmp` 再 mv。
- **只出 arm64**：`defaultConfig.ndk.abiFilters` 对**依赖 AAR 里的预编译桩**不生效
  （实测加完仍有 armeabi-v7a/x86_64 的 libdatastore_shared_counter.so）；
  真正生效的是 `packaging.jniLibs.excludes += setOf("lib/armeabi-v7a/**", "lib/x86_64/**")`。
  复验用 `unzip -Z1 | grep ^lib/` 与 `aapt2 dump badging | grep native-code`。
- **`INTERNET` 必须写在 `src/main/AndroidManifest.xml`**；缺了报「xray 未能在 8 秒内监听」，极误导。
- Windows：VS 生成工具 2022 + `C:\cytest-toolchain\bin\nuget.exe` 必须在 PATH。

## 4. 门禁（v1.0.85 建，别改坏）

- **合并清单根目录是 `build/app/intermediates`**（buildDir 重定向到 `<repo>/build/<module>`）；不能用 `*merged*`（AGP 9 出 `packaged_manifests`），用 `*release*`。
- 签名断言钉死 `EXPECTED_SHA256=54aa5e40…ff6ec860`（新证书，keytool 实测）；再轮换必须同批改。
- 签名材料只在 `android/key.properties`（gitignore）+ CI secret `ANDROID_KEYSTORE_BUNDLE`；
  源码与仓库里**没有** jks、也没有口令，门禁按 error 拦回退。
- apksigner 前缀随版本变：v37 是 `V2 Signer: certificate SHA-256 digest:`，老版 `Signer #1`。只匹配 `.*certificate SHA-256 digest:`。
- jks 有**两处反忽略**（根 .gitignore 与 android/.gitignore），finalize 必须都清 + `check-ignore -q` 自证。
- `check-ignore -q` 才是「是否被忽略」（0=被忽略）；`-v` 是「是否有 pattern 命中」，用它判绿会恒绿。对已跟踪文件恒返回 1 → 配 `--no-index` 才能提前预验。

## 5. UI 铁律

- Scaffold body 包 `SafeArea(top: false)`；M3 压 IconButton 必须 `style: ButtonStyle`。
- 长跑页日志统一 `LogPanel`，不塞进滚动列表。**常驻动画先算帧成本**（本机虚拟显卡，软光栅一帧 30~300ms）。
- 页面文字样式**一律取 `textTheme`**（如设置页行 = titleSmall + bodySmall），
  不要在页面里写死 `fontSize`/`FontWeight.w600`，否则各页字重会漂移。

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
- 测试里判「某页是否出现」不能拿页面标题/导航同名文案（底部导航也有「设置」），
  要用该页独有内容；同理 `skip:` 会让用例在 CI 不执行、覆盖率口径随之漂移。
- `context.select` **不能在 `showModalBottomSheet` 的 builder 里用**（那个 context 不在
  build 栈上，provider 直接断言）；包一层 `Builder` 即可，别退回整页 watch。
- 系统字号 2.0x 实测溢出两处（抓取页 53px / 推送页 66px）：`Row` + `Spacer` + 两个
  会随字号变宽的按钮/文字必定爆，改 `Wrap` 或 `Expanded` + 省略号。守卫用例见
  `test/text_scale_test.dart`（判 `takeException()`，不匹配文案）。
- 只信报告会翻车：一律 grep/`git show` 复核。
- 本机「没网」先看 v2rayN 10808；`Platform.isWindows` 要排除测试进程（`FLUTTER_TEST`）。

## 8. 遗留

1. 旧 key 与口令永久留在 git 历史（`git show` 可取回），但已作废：新签名版已发布，旧 key 签的包
   仍能覆盖**未重装**的旧安装 —— 只剩这一个残余风险，无法从代码侧关闭。
2. 设置「切走就丢」依赖 `AppLifecycleListener`，设置页常驻不 dispose → 必须真机验。
4. 上帝对象拆分顺序：`LinkResultTable` → `ProxyIpStore` → `LogBus` → 最后 `ProbeScheduler`。
