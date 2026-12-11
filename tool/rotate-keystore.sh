#!/usr/bin/env bash
# 签名密钥轮换：分三阶段，每阶段都可独立停下，且默认不销毁任何东西。
#
# 为什么必须分阶段（审查定论，见 deliverables/gstack/full-review-cytest-flutter-2026-12-10.md）：
#   `android/app/cytest-release.jks` 与口令 `cytest123` 已在**公开仓库**里躺了很久，
#   任何人拿到都能签一个同签名的覆盖包。修法只有轮换。
#   但轮换是单向门：一旦换成新 key，**旧 key 签的包就成了触达存量用户的唯一渠道**。
#   所以顺序是硬约束 —— 先用旧 key 发一版「通知版」，再换 key，顺序颠倒就永久失去窗口。
#
# 用法：
#   bash tool/rotate-keystore.sh status     # 看当前状态（只读，随时可跑）
#   bash tool/rotate-keystore.sh bundle     # 阶段一：把当前 keystore 打成 CI secret 包
#   bash tool/rotate-keystore.sh rotate     # 阶段二：生成新 keystore（要求先确认通知版已发）
#   bash tool/rotate-keystore.sh finalize   # 阶段三：把旧 jks 移出版本控制
#
# 口令一律从环境变量读，不走命令行参数 —— 命令行会进 shell history 和进程列表。

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

JKS="android/app/cytest-release.jks"
KEY_PROPS="android/key.properties"
OUT_DIR="dist/keystore"
ALIAS="cytest"

# keytool 优先用 Android Studio 自带 JBR（env.sh 里就是这套）
KEYTOOL=""
for c in "${JAVA_HOME:-}/bin/keytool" "/c/Program Files/Android/Android Studio/jbr/bin/keytool"; do
  [ -x "$c" ] && KEYTOOL="$c" && break
done
if [ -z "$KEYTOOL" ]; then
  command -v keytool >/dev/null 2>&1 && KEYTOOL="$(command -v keytool)"
fi

die() { echo "✗ $*" >&2; exit 1; }
need_keytool() { [ -n "$KEYTOOL" ] || die "找不到 keytool。先 source /c/cytest-toolchain/env.sh，或设置 JAVA_HOME。"; }

cmd_status() {
  echo "== 仓库状态"
  # 规则集预检：`--no-index` 让 check-ignore 忽略「当前是否被跟踪」，只回答
  # 「如果现在 untrack，它会被忽略吗」。这是轮换前**唯一零风险**发现
  # 「finalize 会把旧 key 变成可被 git add 捡回」的手段。
  if git check-ignore -q --no-index "$JKS"; then
    echo "  finalize 后     : ✅ 会被忽略（旧 key 不会回到仓库）"
  else
    echo "  finalize 后     : 🔴 不会被忽略 —— 旧 key 会在下次 git add -A 时回到仓库"
    git check-ignore -v --no-index "$JKS" 2>/dev/null | sed 's/^/     /' || true
    echo "    修法：删掉 android/.gitignore 里的 !app/cytest-release.jks"
  fi
  if git ls-files --error-unmatch "$JKS" >/dev/null 2>&1; then
    echo "  $JKS            : 仍在版本控制内（🔴 未轮换）"
  else
    echo "  $JKS            : 未跟踪（✅ 已轮换）"
  fi
  if grep -qE 'storePassword *= *"' android/app/build.gradle.kts; then
    echo "  build.gradle.kts: 口令明文（🔴 未轮换）"
  else
    echo "  build.gradle.kts: 已改读 key.properties（✅ 已轮换）"
  fi
  [ -f "$KEY_PROPS" ] && echo "  $KEY_PROPS : 存在" || echo "  $KEY_PROPS : 不存在"
  echo
  echo "== 现有 keystore 证书（用来确认轮换前后确实换了 key）"
  if [ -f "$JKS" ]; then
    need_keytool
    "$KEYTOOL" -list -v -keystore "$JKS" -storepass "${CYTEST_STORE_PASSWORD:-cytest123}" 2>/dev/null |
      grep -E "SHA256:" | sed 's/^ */  /' || echo "  读取失败（口令不是默认值？用 CYTEST_STORE_PASSWORD 传）"
  else
    echo "  文件不存在"
  fi
}

# 阶段一：把「当前」keystore + key.properties 打成一个 base64 包。
# 现在打的是旧 key —— 它没有安全价值（旧 key 本来就在仓库里），
# 唯一作用是**先把 CI 的注入通道跑通**，让轮换那天只改 secret 内容、不改流水线。
cmd_bundle() {
  [ -f "$JKS" ] || die "$JKS 不存在"
  mkdir -p "$OUT_DIR"
  local pass="${CYTEST_STORE_PASSWORD:-}"
  [ -n "$pass" ] || die "请用 CYTEST_STORE_PASSWORD 提供当前 keystore 口令（默认是 cytest123，但它已泄露，轮换后必须换）"

  cat > "$OUT_DIR/key.properties" <<EOF
storeFile=$JKS
storePassword=$pass
keyAlias=$ALIAS
keyPassword=$pass
EOF

  tar -czf "$OUT_DIR/keystore-bundle.tar.gz" -C "$REPO" "$JKS" "$KEY_PROPS"
  base64 < "$OUT_DIR/keystore-bundle.tar.gz" > "$OUT_DIR/keystore-bundle.b64"

  echo "✓ 已生成 $OUT_DIR/keystore-bundle.b64（$(wc -c < "$OUT_DIR/keystore-bundle.b64") 字节）"
  echo
  echo "下一步：把它写进 GitHub secret ANDROID_KEYSTORE_BUNDLE。"
  echo "  有 gh CLI：  gh secret set ANDROID_KEYSTORE_BUNDLE < $OUT_DIR/keystore-bundle.b64"
  echo "  没 gh CLI：  仓库 Settings → Secrets and variables → Actions → New repository secret"
  echo "              名字 ANDROID_KEYSTORE_BUNDLE，值粘贴 b64 全文"
  echo
  echo "⚠️ $OUT_DIR 已被 .gitignore 的 dist/ 覆盖，不会误提交。"
}

# 阶段二：生成新 keystore。默认拒绝执行，除非明确确认通知版已发布。
cmd_rotate() {
  need_keytool
  if [ "${CYTEST_CONFIRM_NOTIFICATION_RELEASED:-}" != "yes" ]; then
    cat >&2 <<'EOF'
✗ 拒绝执行：这一步是单向门。

  必须先完成：用**旧 key** 打一版「最后版本」并发出去，内容只说明
  「签名已更换，需卸载重装」，附新包地址。因为新 key 签的包在旧包上
  装不上（INSTALL_FAILED_UPDATE_INCOMPATIBLE），而旧 key 是你唯一还能
  触达存量用户的渠道。这一步跳过，窗口就永久关闭。

  确认通知版已经发布、且给了用户足够的升级时间后，再执行：
      CYTEST_CONFIRM_NOTIFICATION_RELEASED=yes CYTEST_NEW_STORE_PASSWORD='...' \
        bash tool/rotate-keystore.sh rotate
EOF
    exit 1
  fi

  local newpass="${CYTEST_NEW_STORE_PASSWORD:-}"
  [ -n "$newpass" ] || die "请用 CYTEST_NEW_STORE_PASSWORD 提供新口令"
  if [ "$newpass" = "cytest123" ]; then
    die "新口令不能沿用 cytest123 —— 它已经在公开仓库的历史里了，等于没换"
  fi
  [ ${#newpass} -ge 12 ] || die "新口令至少 12 位（keystore 口令是离线爆破的，短口令没有意义）"

  local backup="$OUT_DIR/cytest-release.jks.bak-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$OUT_DIR"
  cp "$JKS" "$backup"
  echo "✓ 旧 keystore 已备份到 $backup"

  # 同名文件、不同 key：文件名不变，只有内容变。这样 storeFile 的路径不用跟着改，
  # 少一个「改了一处漏了一处」的机会。
  rm -f "$JKS"
  "$KEYTOOL" -genkeypair \
    -keystore "$JKS" \
    -alias "$ALIAS" \
    -keyalg RSA -keysize 4096 -validity 10000 \
    -storepass "$newpass" -keypass "$newpass" \
    -dname "CN=cytest, OU=personal, O=cytest, L=Beijing, ST=Beijing, C=CN"

  cat > "$KEY_PROPS" <<EOF
storeFile=$JKS
storePassword=$newpass
keyAlias=$ALIAS
keyPassword=$newpass
EOF

  echo "✓ 新 keystore 已生成，$KEY_PROPS 已写好（两者都已被 .gitignore 忽略）"
  echo
  echo "现在必须做的事（顺序不能变）："
  echo "  1. 改 android/app/build.gradle.kts：signingConfigs.release 改读 $KEY_PROPS"
  echo "     （已经支持了：有 key.properties 就优先读它，没有则回落仓库内旧 jks）"
  echo "  2. bash tool/rotate-keystore.sh bundle   # 重新打 secret 包（这次是新 key）"
  echo "  3. 覆盖 GitHub secret ANDROID_KEYSTORE_BUNDLE"
  echo "  4. bash tool/rotate-keystore.sh finalize # 把旧 jks 移出版本控制"
  echo "  5. 改 .github/workflows/build.yml 的 EXPECTED_SHA256（Signing assertion 一步）"
  echo "     值 = 上面打印的新证书 SHA256（去冒号、转小写）。"
  echo "     ⚠️ 这一步只在「用新 key 发第一版」时才做；发旧 key 通知版时必须保持旧值，"
  echo "        否则门禁会红。人执行轮换时看的是这里的输出，不是 yml 注释 —— 别漏。"
  echo
  echo "⚠️ 版本号必须 +1：pubspec.yaml 的 version 是唯一版本源，CI 会断言 tag 与它一致。"
}

# 阶段三：停止跟踪旧 jks，并去掉 .gitignore 里的反忽略规则。
# 只动索引，不删本地文件 —— 本地那份还要用来给存量用户签最后一版。
cmd_finalize() {
  # ⚠️ 顺序：**先清反忽略规则，再做前置否决**。
  # 反过来会死锁 —— 否决要求「规则集已经安全」，而清理规则是唯一让它变安全的
  # 动作，于是这条命令永远跑不完（早期版本就是这个顺序，实测被自己的检查卡住）。
  #
  # 反忽略规则有**两处**（git 规则：更深目录的 .gitignore 优先）：
  #   .gitignore          !android/app/cytest-release.jks
  #   android/.gitignore  !app/cytest-release.jks        ← 早期只删了上面那条，
  # 结果 `git rm --cached` 之后文件仍未被忽略 → 变成 untracked，下一次
  # `git add -A` 就把旧 key 原样加回仓库，而这里还会打印「✓ 已删除」。
  if grep -q '^!android/app/cytest-release.jks$' .gitignore; then
    sed -i '/^!android\/app\/cytest-release.jks$/d' .gitignore
    echo "✓ 已删除根 .gitignore 里的反忽略规则"
  fi
  if grep -q '^!app/cytest-release.jks$' android/.gitignore; then
    sed -i '/^!app\/cytest-release.jks$/d' android/.gitignore
    echo "✓ 已删除 android/.gitignore 里的反忽略规则"
  fi

  # 前置否决：规则集必须先自证「untrack 之后会被忽略」。否则 finalize 只是
  # 把旧 key 从索引里拿出来、让它变成未忽略文件，下一次 `git add -A` 原样捡回，
  # 而脚本还会打印「✓ 已删除反忽略规则」—— 轮换白做且无任何红信号。
  # 注意 `-q` 才是「是否被忽略」（0=被忽略），`-v` 的退出码是「是否有 pattern
  # 命中」，否定 pattern 也算命中，用它判绿会恒绿。
  if ! git check-ignore -q --no-index "$JKS"; then
    git check-ignore -v --no-index "$JKS" 2>/dev/null | sed 's/^/    /' || true
    die "拒绝 finalize：$JKS 在 untrack 之后仍不会被忽略 —— 还有反忽略规则没清掉"
  fi
  if ! git ls-files --error-unmatch "$JKS" >/dev/null 2>&1; then
    echo "✓ $JKS 已不在版本控制内，无需处理"
  else
    git rm --cached "$JKS"
    echo "✓ 已从索引移除 $JKS（本地文件保留）"
  fi

  if ! git check-ignore -q "$JKS"; then
    die "finalize 失败：$JKS 清理后仍未被忽略（还有反忽略规则没清干净），下一次 git add -A 会把旧 key 加回来"
  fi
  echo "✓ 自证通过：$JKS 已被忽略（git check-ignore 命中）"

  echo
  echo "剩余手工步骤："
  echo "  · 确认 android/app/build.gradle.kts 的回落分支仍能跑（有 key.properties 时优先读它，"
  echo "    没有则回落到报错 —— 轮换完成后仓库内已无 jks，回落分支必须 fail-loud）"
  echo "  · .github/workflows/build.yml 的 Keystore rotation pending 从 ::warning:: 改成 ::error::"
  echo "  · 提交后确认 CI 绿、且仓库里 git ls-files '*.jks' 为空"
}

case "${1:-status}" in
  status)   cmd_status ;;
  bundle)   cmd_bundle ;;
  rotate)   cmd_rotate ;;
  finalize) cmd_finalize ;;
  *) die "未知子命令：$1（可用：status / bundle / rotate / finalize）" ;;
esac
