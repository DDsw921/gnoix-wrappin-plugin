#!/usr/bin/env bash
#
# package.sh — 把编译产物打成 .gnoixplugin
#
# 产物结构（与 ModulePluginLoader.locateBinary 的探测规则一致）：
#   WrapPinLocation.gnoixplugin/
#   ├─ manifest.json
#   └─ WrapPinLocation.framework/
#      ├─ WrapPinLocation
#      └─ Info.plist
#
# 用法：./Build/package.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"
NAME="WrapPinLocation.gnoixplugin"
BUNDLE="$OUT/$NAME"

if [[ ! -d "$OUT/WrapPinLocation.framework" ]]; then
  echo "✗ 还没编译，请先运行 ./Build/build.sh" >&2
  exit 2
fi

echo "→ 组装 $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE"
cp -R "$OUT/WrapPinLocation.framework" "$BUNDLE/"
cp "$ROOT/manifest.json" "$BUNDLE/manifest.json"

echo "→ 自检 manifest"
python3 - "$BUNDLE" <<'PY'
import json, os, sys
bundle = sys.argv[1]
m = json.load(open(os.path.join(bundle, "manifest.json"), encoding="utf-8"))
required = ["id", "name", "version", "apiVersion", "entryClass"]
missing = [k for k in required if k not in m]
if missing:
    sys.exit(f"✗ manifest 缺少字段: {missing}")
if m["apiVersion"] != 1:
    sys.exit(f"✗ apiVersion 必须为 1，当前 {m['apiVersion']}")
binary = m.get("binaryPath") or "WrapPinLocation.framework/WrapPinLocation"
path = os.path.join(bundle, binary)
if not os.path.isfile(path):
    sys.exit(f"✗ 动态库不存在: {binary}")
print(f"✓ {m['id']} v{m['version']} apiVersion={m['apiVersion']} entry={m['entryClass']}")
PY

echo "→ 打包 zip（可选，便于传文件）"
(cd "$OUT" && /usr/bin/zip -qry "${NAME}.zip" "$NAME")

echo
echo "✓ 完成：$BUNDLE"
echo "  安装：Gnoix → 插件管理 → 导入 ${NAME}（分发证书模式需要「内嵌插件并重签安装」）"
