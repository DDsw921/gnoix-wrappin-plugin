#!/usr/bin/env bash
#
# ci_build.sh — 一条命令从零到 .gnoixplugin
#
# 干什么：
#   1. 从 Gnoix 公开仓库拉一份宿主源码（只为拿 PluginKit 契约层）
#   2. pod install（契约层只依赖 Kingfisher）
#   3. 用 xcodebuild 把 GnoixPluginKit.framework 编出来
#   4. 编译本插件 → 打包 .gnoixplugin
#
# 前置：macOS + Xcode 16+ + CocoaPods。什么都不用手动准备。
#   brew install cocoapods   # 若没有 pod
#
# 用法：
#   ./tools/ci_build.sh
#   GNOIX_REF=<sha> ./tools/ci_build.sh     # 钉到指定宿主版本
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${GNOIX_WORKDIR:-$ROOT/.ci/gnoix}"
GNOIX_REPO="${GNOIX_REPO:-https://github.com/oilycn/Gnoix.git}"
GNOIX_REF="${GNOIX_REF:-df1721a47e8ef39b04d91a8a9828fdfd04718ea0}"
FW_DIR="$WORK/build/Release-iphoneos"

echo "=============================================="
echo " WrapPinLocation → .gnoixplugin"
echo " 宿主契约版本: $GNOIX_REF"
echo "=============================================="

command -v xcodebuild >/dev/null || { echo "✗ 没有 xcodebuild，先装 Xcode。" >&2; exit 2; }
command -v pod >/dev/null || { echo "✗ 没有 CocoaPods。执行：brew install cocoapods" >&2; exit 2; }

if [[ ! -f "$FW_DIR/GnoixPluginKit.framework/GnoixPluginKit" ]]; then
  echo
  echo "→ [1/4] 拉取 Gnoix 源码（只取 PluginKit）"
  if [[ ! -d "$WORK/.git" ]]; then
    rm -rf "$WORK"
    git clone --filter=blob:none --no-checkout "$GNOIX_REPO" "$WORK"
  fi
  git -C "$WORK" fetch --depth 1 origin "$GNOIX_REF"
  git -C "$WORK" checkout --detach FETCH_HEAD

  echo
  echo "→ [2/4] pod install"
  (cd "$WORK" && pod install --repo-update)

  echo
  echo "→ [3/4] 编译 GnoixPluginKit.framework"
  echo "  a) 先构建 CocoaPods 依赖（契约层 import Kingfisher，单独 -target 不会带上它）"
  (cd "$WORK" && xcodebuild \
    -project Pods/Pods.xcodeproj \
    -alltargets \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    SYMROOT="$WORK/build" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    build)

  echo "  b) 再构建宿主契约层"
  (cd "$WORK" && xcodebuild \
    -project Gnoix.xcodeproj \
    -target GnoixPluginKit \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    SYMROOT="$WORK/build" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    build)

  [[ -f "$FW_DIR/GnoixPluginKit.framework/GnoixPluginKit" ]] || { echo "✗ 契约层没编出来：$FW_DIR" >&2; exit 2; }
else
  echo "→ 复用已编好的契约层：$FW_DIR/GnoixPluginKit.framework"
fi

echo
echo "→ [3.5/4] 准备内嵌的全量版 IDevice（v1.0.52 重新启用，同 v1.0.47）"
# 宿主 v1.3.40 起 IDevice.framework 被精简（导出 28785 → 101），rp_pairing_file_from_bytes /
# rp_pairing_file_to_bytes / adapter_connect / rsd_get_services 全部消失，插件在真机上
# 只能报「IDevice.framework 符号不可用 → 所有链路都连不上」。所以从 v1.3.39 拿一份全量版内嵌。
IDEVICE_BIN="$WORK/Frameworks/IDevice.framework/IDevice"
is_full_idevice() {
  [[ -f "$1" ]] && grep -aq "adapter_connect" "$1" && grep -aq "rp_pairing_file_from_bytes" "$1"
}
if ! is_full_idevice "$IDEVICE_BIN"; then
  mkdir -p "$WORK/Frameworks/IDevice.framework"
  echo "  现有 IDevice 是精简版或不存在，从 v1.3.39 下载全量版…"
  for url in \
    "https://raw.githubusercontent.com/oilycn/Gnoix/v1.3.39/Frameworks/IDevice.framework/IDevice" \
    "https://github.com/oilycn/Gnoix/raw/v1.3.39/Frameworks/IDevice.framework/IDevice"
  do
    curl -fsSL --retry 3 --max-time 300 "$url" -o "$IDEVICE_BIN" && is_full_idevice "$IDEVICE_BIN" && break
    rm -f "$IDEVICE_BIN"
  done
fi
if is_full_idevice "$IDEVICE_BIN"; then
  echo "  IDevice = $(stat -f%z "$IDEVICE_BIN") 字节（全量版应为 9181072），符号齐全"
  GNOIX_IDEVICE_ARG="$IDEVICE_BIN"
else
  echo "  ⚠ 没拿到全量版 IDevice，插件将只能依赖宿主那份（v1.3.40 上不可用）"
  GNOIX_IDEVICE_ARG=""
fi

echo
echo "→ [4/4] 编译插件 + 打包"
GNOIX_PLUGINKIT="$FW_DIR" GNOIX_IDEVICE="$GNOIX_IDEVICE_ARG" "$ROOT/Build/build.sh"
"$ROOT/Build/package.sh"

echo
echo "=============================================="
echo " 产物：$ROOT/dist/WrapPinLocation.gnoixplugin.zip"
echo "=============================================="
