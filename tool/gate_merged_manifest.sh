#!/usr/bin/env bash
# 合并清单层的备份策略门禁（本地版，CI 里是同逻辑的另一份）。
#
# 为什么需要本地版：`tool/precheck.sh` 只跑源清单那一层，合并清单要等出包后
# 才有（AGP 编译期生成）。发版前想在本地提前验一次，这是唯一手段。
#
# 用法：先 flutter build apk --release，然后 bash tool/gate_merged_manifest.sh
set -euo pipefail

# 根目录必须是 build/app/intermediates：android/build.gradle.kts 把
# rootProject.buildDirectory 重定向到 <repo>/build/<module>，所以 app 模块产物
# 落在 build/app/ 下（APK 也是从 build/app/outputs/flutter-apk/ 取的）。
# 写成 android/app/build/... 会永远找不到 —— 每个 tag 都卡在这里。
#
# 也不能只匹配 '*merged*'：AGP 9 实际产出 packaged_manifests，名字里没有 merged。
# -print -quit 而不是 `| head -1`：pipefail 下 head 提前关管道会给 find SIGPIPE。
F=$(find build/app/intermediates -name AndroidManifest.xml -path '*release*' -print -quit 2>/dev/null || true)
if [ -z "$F" ]; then
  F=$(find build/app/intermediates -name AndroidManifest.xml -print -quit 2>/dev/null || true)
fi
if [ -z "$F" ]; then
  echo '::error title=找不到合并清单::build/app/intermediates 下没有 AndroidManifest.xml —— 先 flutter build apk --release（AGP 换了输出路径？）'
  exit 1
fi

# ---- 提取器 + 自检 ----
# 与源清单层**逐字一致**（这一块在 build.yml 两层与 tool/precheck.sh
# 第 5 步各有一份，改一处改三处）。刻意逐字一致，让漂移能 diff 出来。
# 注意：提取器与自检一致，但两层的**断言集不同**（合并层只断言
# allowBackup，避免依赖库注入合法取值造成假红）——抽公共脚本时
# 不要把两层合并成一份配置。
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

# 自检必须双向 + 限定作用域（理由同源清单层）。
probe() {  # $1=期望(match|nomatch) $2=样本 $3=失败说明
  local got=nomatch
  if printf '%s\n' "$2" | app_tag | grep -q 'allowBackup="false"'; then got=match; fi
  if [ "$got" != "$1" ]; then
    echo "::error title=门禁自检失败::$3"
    exit 1
  fi
}
probe nomatch '<manifest><!-- android:allowBackup="false" --><application android:label="x"></application></manifest>' '注释里的字面量被当成了真实属性（fail-open）'
probe match   '<manifest><application android:allowBackup="false"></application></manifest>' '提取器取不到真属性（恒返回空？），门禁已失效'
probe nomatch '<manifest><application android:allowBackup="true"><activity android:allowBackup="false"/></application></manifest>' '提取器越过了起始标签，把子标签属性当成了 application 的（fail-open）'

TAG=$(app_tag "$F")
if [ -z "$TAG" ]; then
  echo "::error title=合并清单里找不到 application 标签::结构异常（$F）"
  exit 1
fi
if ! printf '%s' "$TAG" | grep -q 'android:allowBackup'; then
  echo "::error title=合并清单无 allowBackup::未声明即默认 true（$F）"
  exit 1
fi
if ! printf '%s' "$TAG" | grep -q 'android:allowBackup="false"'; then
  echo "::error title=合并清单 allowBackup 不是 false::可能被某个依赖库覆盖（$F）"
  exit 1
fi
echo "✓ 合并清单 allowBackup=false（$F）"
