#!/usr/bin/env bash
# 推送前的本地闸门：与 CI 的 build job 同口径（format → analyze → test → 覆盖率地板）。
#
# 定位：本地脚本只是「比等 CI 更快」，**不再是唯一防线**——push main 也会在 CI
# 跑同一套（见 .github/workflows/build.yml 的 Format check / Analyze / Unit tests /
# Coverage floor）。2026-11-21 踩过：只跑了 lib 的 analyze，漏掉 lib/ui/home.dart
# 里一个 unused_local_variable，CI 直接红（本地 analyze 用的是旧时间点）。
set -euo pipefail

# 允许从任意目录调用：切到仓库根，否则 source toolchain.sh 与相对路径都会失效。
cd "$(dirname "${BASH_SOURCE[0]}")/.."
source toolchain.sh >/dev/null 2>&1

fail() { echo "✗ $*，停止推送"; exit 1; }

# ---- 0. 版本源 --------------------------------------------------------------
# 单一版本源 = `pubspec.yaml` 的 `version: x.y.z+n`。CI 的 Resolve version 从
# 同一行取 build-name/build-number，并断言与 tag 一致（不一致直接红）。
# 这里只预检格式：写错时 CI 会在 Resolve 步骤失败，本地提前两分钟就能发现。
V=$(sed -nE 's/^version: *([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+) *$/\1 \2/p' pubspec.yaml)
[ -n "$V" ] || fail 'pubspec.yaml 的 version 必须是 `x.y.z+n` 形式'
echo "✓ 版本源 pubspec=${V// /+}"

# ---- 1. 格式 ----------------------------------------------------------------
# 与 CI 的 Format check 同一范围：lib test。不含 packages/（vendor 进来的
# flutter_inappwebview_android，格式化它只会和上游永远对不上）。
echo "== dart format"
if ! fmt_out=$(dart format --output=none --set-exit-if-changed lib test 2>&1); then
  printf '%s\n' "$fmt_out" | tail -20
  fail "有文件未格式化（修：dart format lib test）"
fi
echo "✓ 格式一致"

# ---- 2. analyze -------------------------------------------------------------
# 直接看退出码，**不再用 `flutter analyze | grep ...` 判结果**。
# 旧实现的漏洞：analyze 失败时退出码非零，但若输出不匹配 grep 的模式，grep 也
# 非零，pipefail 取最右非零 → 整个 if 判为假 → 失败被吞掉、脚本继续往下跑。
# 在 --no-fatal-infos 下 warning/error 本身就会让退出码非零，所以看退出码就够。
echo "== flutter analyze (warning 致命)"
if ! analyze_out=$(flutter analyze --no-fatal-infos 2>&1); then
  printf '%s\n' "$analyze_out" | tail -30
  fail "analyze 有 warning/error"
fi
printf '%s\n' "$analyze_out" | tail -2
echo "✓ 0 warning / 0 error"

# ---- 3. test ----------------------------------------------------------------
# 显式收集退出码，并把失败输出露出来。旧写法 `flutter test | tail -3` 在
# pipefail 下退出码其实是对的，但只留 3 行会把真正的失败原因截掉——失败信息
# 的质量决定这个脚本会不会被人用 `|| true` 绕过去。
echo "== flutter test"
if ! test_out=$(flutter test --coverage 2>&1); then
  printf '%s\n' "$test_out" | tail -40
  fail "测试失败"
fi
printf '%s\n' "$test_out" | tail -3

# ---- 4. 覆盖率地板（与 CI 同值 65%）------------------------------------------
# 基线 67.05%（3817/5693，2026-12-11 重测）。留约 1 个点余量防抖动，不是给退化留空间。
# 补完三个 0% 模块（remote / censys_windows / socks_socket）后应上调到 70。
echo "== coverage floor"
[ -f coverage/lcov.info ] || fail "coverage/lcov.info 不存在（flutter test --coverage 是否真的跑了？）"
pct=$(awk -F: '/^LF:/{f+=$2} /^LH:/{h+=$2} END{ if (f==0) printf "0.00"; else printf "%.2f", h*100/f }' coverage/lcov.info)
echo "行覆盖率 ${pct}%（地板 65%）"
awk -v p="$pct" 'BEGIN{ exit (p+0 < 65) ? 1 : 0 }' || fail "覆盖率 ${pct}% < 65%"
echo "✓ 覆盖率达标"

# ---- 5. 备份策略（源清单）----------------------------------------------------
# 与 CI 的 "Backup policy gate (source manifest)" 同逻辑：先剥 XML 注释，再只取
# <application ...> 起始标签内的属性区，然后三条属性全按 error 断言。
#
# ⚠️ 下面「提取器 + 自检」这一块与 .github/workflows/build.yml 的两层门禁
#    **逐字一致**，共三份副本，改一处必须改三处。刻意保持逐字一致，让漂移
#    能用 diff 一眼看出来。本轮约束只允许改这两个文件，所以没抽公共脚本。
#    注意：三份的**断言集不同**——合并层只断言 allowBackup（避免依赖库注入
#    合法取值造成假红），抽公共脚本时不要把两层合并成一份配置。
#
# 为什么不能直接 grep 整个文件：清单注释里讨论过这三个属性名，真实属性被删、
# 注释留着时，全文件 grep 仍然命中 → 门禁永远绿（fail-open）。
echo "== backup policy"
M=android/app/src/main/AndroidManifest.xml
[ -f "$M" ] || fail "找不到 $M"

app_tag() {
  awk '
    {
      line = $0; out = ""
      while (line != "") {
        if (inc) { p = index(line, "-->"); if (p) { line = substr(line, p+3); inc = 0 } else { line = "" } }
        else     { p = index(line, "<!--"); if (p) { out = out substr(line, 1, p-1); line = substr(line, p+4); inc = 1 } else { out = out line; line = "" } }
      }
      if (!f) { p = index(out, "<application"); if (p) { f = 1; out = substr(out, p) } }
      if (f) { q = index(out, ">"); if (q) { printf "%s", buf substr(out, 1, q); exit } buf = buf out " " }
    }' "${1:--}"
}

# 自检必须双向 + 限定作用域（只测一个方向的自检会撒谎）：
#   ① 只测「不该命中的不命中」→ 提取器退化成恒返回空时仍绿，门禁已废；
#   ② 不测作用域 → 单行清单下吞掉子标签，子标签的 false 顶掉 application 的 true。
probe() {  # $1=期望(match|nomatch) $2=样本 $3=失败说明
  local got=nomatch
  if printf '%s\n' "$2" | app_tag | grep -q 'allowBackup="false"'; then got=match; fi
  if [ "$got" != "$1" ]; then
    # 这里故意用 echo+exit 而不是 fail()：为了让这一块与 build.yml 里的那份
    # **逐字一致**（只有逐字一致，漂移才能用 diff 一眼看出来）。本地会多打一行
    # GitHub annotation 语法，不影响可读性。
    echo "::error title=门禁自检失败::$3"
    exit 1
  fi
}
probe nomatch '<manifest><!-- android:allowBackup="false" --><application android:label="x"></application></manifest>' '注释里的字面量被当成了真实属性（fail-open）'
probe match   '<manifest><application android:allowBackup="false"></application></manifest>' '提取器取不到真属性（恒返回空？），门禁已失效'
probe nomatch '<manifest><application android:allowBackup="true"><activity android:allowBackup="false"/></application></manifest>' '提取器越过了起始标签，把子标签属性当成了 application 的（fail-open）'

TAG=$(app_tag "$M")
[ -n "$TAG" ] || fail "$M 里找不到 <application ...>，结构异常"

printf '%s' "$TAG" | grep -q 'android:allowBackup' \
  || fail '未声明 android:allowBackup（默认 true，私钥与凭据会进云备份）'
printf '%s' "$TAG" | grep -q 'android:allowBackup="false"' \
  || fail 'android:allowBackup 不是 "false"'
printf '%s' "$TAG" | grep -q 'android:fullBackupContent="false"' \
  || fail 'android:fullBackupContent 不是 "false"（API 29-30 只读这个属性）'
printf '%s' "$TAG" | grep -q 'android:dataExtractionRules="@xml/data_extraction_rules"' \
  || fail 'android:dataExtractionRules 未指向 @xml/data_extraction_rules（API 31+）'
[ -f android/app/src/main/res/xml/data_extraction_rules.xml ] \
  || fail 'data_extraction_rules.xml 不存在'
echo "✓ 备份策略三条属性齐备"

# 注：合并清单那一层（依赖库可能覆盖 allowBackup）需要先出包，本地不跑——
# 由 CI 在 Build release APK 之后执行，见 build.yml "Backup policy gate
# (merged manifest)"。

echo "✓ 全部闸门通过"
