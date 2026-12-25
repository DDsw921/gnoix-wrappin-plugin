#!/usr/bin/env bash
#
# build.sh — 把插件源码编译成 WrapPinLocation.framework
#
# 唯一需要的前置：一台装了 Xcode 16+ 的 macOS。
# GnoixPluginKit 不用你手搓，tools/ci_build.sh 会从 Gnoix 公开仓库现拉现编。
#
# 用法：
#   GNOIX_PLUGINKIT=/path/to/dir/containing/GnoixPluginKit.framework ./Build/build.sh
#   （也可以直接指到 .framework 本身，脚本会自己找父目录）
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/dist"
FRAMEWORK="$OUT/WrapPinLocation.framework"
MODULE="WrapPinLocation"
TARGET="arm64-apple-ios17.0"

if [[ -z "${GNOIX_PLUGINKIT:-}" ]]; then
  echo "✗ 缺少 GNOIX_PLUGINKIT。请指向包含 GnoixPluginKit.framework 的目录。" >&2
  echo "  没有现成的？先跑 tools/ci_build.sh，它会把宿主契约层编出来。" >&2
  exit 2
fi

# 允许直接传 .framework 路径，或传 framework 所在目录
if [[ "$GNOIX_PLUGINKIT" == *.framework ]]; then
  FW_DIR="$(cd "$GNOIX_PLUGINKIT/.." && pwd)"
else
  FW_DIR="$(cd "$GNOIX_PLUGINKIT" && pwd)"
fi

if [[ ! -d "$FW_DIR/GnoixPluginKit.framework" ]]; then
  echo "✗ $FW_DIR 下没有 GnoixPluginKit.framework" >&2
  echo "  当前内容：" >&2
  ls -1 "$FW_DIR" 2>/dev/null | head -20 >&2
  exit 2
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
if [[ ! -d "$SDK_PATH" ]]; then
  echo "✗ 找不到 iPhoneOS SDK，请确认已安装 Xcode 命令行工具。" >&2
  exit 2
fi

echo "→ 清理 $OUT"
rm -rf "$OUT"
mkdir -p "$FRAMEWORK"

SOURCES=()
while IFS= read -r file; do SOURCES+=("$file"); done < <(find "$ROOT/Sources" -name '*.swift' | sort)

if [[ ${#SOURCES[@]} -eq 0 ]]; then
  echo "✗ Sources 下没有 Swift 文件" >&2
  exit 2
fi

echo "→ 编译 ${#SOURCES[@]} 个源文件 → $FRAMEWORK/$MODULE"
echo "  GnoixPluginKit = $FW_DIR/GnoixPluginKit.framework"

# 链接 GnoixPluginKit 走 @rpath，运行时由宿主（App.app/Frameworks）提供。
# 同时保留 -undefined dynamic_lookup：宿主版本差异导致的个别符号缺失不会在链接期炸掉整个插件。
xcrun --sdk iphoneos swiftc \
  -target "$TARGET" \
  -sdk "$SDK_PATH" \
  -emit-library \
  -module-name "$MODULE" \
  -O -whole-module-optimization \
  -F "$FW_DIR" \
  -framework GnoixPluginKit \
  -import-objc-header "$ROOT/Sources/Support/WrapPinFFI.h" \
  -Xlinker -undefined -Xlinker dynamic_lookup \
  -Xlinker -rpath -Xlinker @executable_path/Frameworks \
  -Xlinker -install_name -Xlinker "@rpath/$MODULE.framework/$MODULE" \
  -o "$FRAMEWORK/$MODULE" \
  "${SOURCES[@]}"

echo "→ 写入 Info.plist"
cp "$ROOT/Build/Info.plist" "$FRAMEWORK/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $MODULE" "$FRAMEWORK/Info.plist" >/dev/null 2>&1 || true

# ---- 内嵌全量版 IDevice（v1.0.52 重新启用，同 v1.0.47）----
# 宿主 v1.3.40 起把 Frameworks/IDevice.framework 换成 3.4MB 的精简构建（导出 28785 → 101），
# 插件依赖的 rp_pairing_file_from_bytes / rp_pairing_file_to_bytes / adapter_* / rsd_get_services
# 全部消失（真机诊断：IDevice.framework 符号不可用 → 所有链路都连不上），
# 所以插件自带一份 v1.3.39 的全量版（9181072 字节），改名为 WrapIDevice —— 不改名的话
# install name 与宿主那份相同，dyld 会直接返回已加载的精简镜像，符号照样找不到。
IDEVICE_SRC="${GNOIX_IDEVICE:-}"
if [[ -n "$IDEVICE_SRC" && -f "$IDEVICE_SRC" ]]; then
  if ! grep -aq "adapter_connect" "$IDEVICE_SRC"; then
    echo "✗ $IDEVICE_SRC 是精简版 IDevice（二进制里没有 adapter_connect），不能内嵌" >&2
    exit 2
  fi
  DEP="$FRAMEWORK/Frameworks/WrapIDevice.framework"
  mkdir -p "$DEP"
  cp "$IDEVICE_SRC" "$DEP/WrapIDevice"
  chmod 755 "$DEP/WrapIDevice"
  xcrun install_name_tool -id "@rpath/WrapIDevice.framework/WrapIDevice" "$DEP/WrapIDevice"
  cat > "$DEP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>WrapIDevice</string>
	<key>CFBundleIdentifier</key><string>cn.oily.wrappin.wrapidevice</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>WrapIDevice</string>
	<key>CFBundlePackageType</key><string>FMWK</string>
	<key>CFBundleShortVersionString</key><string>1.3.39</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>MinimumOSVersion</key><string>13.0</string>
</dict>
</plist>
PLIST
  codesign --force --sign - --timestamp=none "$DEP" >/dev/null 2>&1 || true
  echo "→ 已内嵌 WrapIDevice.framework（$(stat -f%z "$DEP/WrapIDevice") 字节）"
else
  echo "! 没有 GNOIX_IDEVICE，跳过内嵌 IDevice —— 宿主 v1.3.40 上本插件将不可用"
fi

echo "→ ad-hoc 签名（宿主加载时会用同源证书重新签名）"
codesign --force --sign - --timestamp=none "$FRAMEWORK" >/dev/null

echo "→ 校验产物"
/usr/bin/otool -L "$FRAMEWORK/$MODULE" | sed -n '1,12p'
echo
echo "✓ 完成：$FRAMEWORK"
echo "  下一步：./Build/package.sh  生成可安装的 .gnoixplugin"
