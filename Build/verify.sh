#!/usr/bin/env bash
#
# verify.sh — 不编译也能做的静态自检（Windows / macOS 通用，只要有 bash + python3）
#
# 检查项：
#   1. manifest 必填字段与 apiVersion
#   2. manifest.id 与 Swift 里的 GnoixModuleDescriptor(id:) 一致
#   3. manifest.entryClass 在 Swift 里有 @objc(...) 声明
#   4. 入口类实现了 GnoixPluginEntryPoint 并调用了 ModuleRegistry.register
#   5. 源码没有引用 WrapPin 的私有符号
#
set -uo pipefail

cd "$(dirname "$0")/.." || exit 2
ROOT="$(pwd)"
fail=0

ok()  { printf '  ✓ %s\n' "$*"; }
bad() { printf '  ✗ %s\n' "$*"; fail=$((fail+1)); }

echo "1) manifest"
if ! python3 - <<'PY'
import json, sys
m = json.load(open("manifest.json", encoding="utf-8"))
for key in ("id", "name", "version", "apiVersion", "entryClass"):
    assert key in m, f"manifest 缺少字段 {key}"
assert m["apiVersion"] == 1, f"apiVersion 必须为 1，实际 {m['apiVersion']}"
assert m["entryClass"].strip(), "entryClass 为空"
print("  ✓ id=%s apiVersion=%d entryClass=%s" % (m["id"], m["apiVersion"], m["entryClass"]))
PY
then
  bad "manifest 校验失败"
fi

MANIFEST_ID=$(python3 -c "import json;print(json.load(open('manifest.json',encoding='utf-8'))['id'])" 2>/dev/null)
ENTRY=$(python3 -c "import json;print(json.load(open('manifest.json',encoding='utf-8'))['entryClass'])" 2>/dev/null)

echo "2) 模块 id 一致性"
if grep -rq "id: \"$MANIFEST_ID\"" Sources; then
  ok "Swift 里存在 id: \"$MANIFEST_ID\""
else
  bad "Swift 里找不到 id: \"$MANIFEST_ID\"（宿主会判定注册失败）"
fi

echo "3) 入口类"
if grep -rqF "@objc($ENTRY)" Sources; then
  ok "@objc($ENTRY) 已声明"
else
  bad "缺少 @objc($ENTRY)"
fi

echo "4) 协议实现"
grep -rq "GnoixPluginEntryPoint" Sources && ok "实现了 GnoixPluginEntryPoint" || bad "入口类未实现 GnoixPluginEntryPoint"
grep -rq "ModuleRegistry.shared.register" Sources && ok "调用了 ModuleRegistry.shared.register" || bad "没有注册模块"

echo "5) 无 WrapPin 私有符号"
HITS=$(grep -rn -E "suversal|WrapPin\.app|/Users/sue" Sources | grep -vc "//" || true)
if [[ "${HITS:-0}" == "0" ]]; then
  ok "源码不含 WrapPin 私有符号"
else
  bad "发现 ${HITS} 处可疑引用"
  grep -rn -E "suversal|WrapPin\.app|/Users/sue" Sources | grep -v "//" || true
fi

echo "6) 源码规模"
COUNT=$(find Sources -name '*.swift' | wc -l | tr -d ' ')
LINES=$(python3 -c "import glob;print(sum(1 for f in glob.glob('Sources/**/*.swift',recursive=True) for _ in open(f,encoding='utf-8')))")
ok "$COUNT 个文件 / $LINES 行"

echo
if [[ "$fail" == "0" ]]; then
  echo "✓ 自检通过"
else
  echo "✗ 有 $fail 项未通过"
  exit 1
fi
