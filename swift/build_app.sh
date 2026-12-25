#!/bin/bash
# 构建 Swift 版 SmartPDF Pro 的 macOS 应用包。
# 用法：./swift/build_app.sh [release|debug] [arm64]
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-release}"
if [[ $# -gt 2 || ( $# -eq 2 && "$2" != "arm64" ) ]]; then
  echo 'Swift 版仅支持 Apple Silicon (arm64)' >&2
  exit 1
fi

case "$MODE" in
  release) SWIFT_FLAGS="-c release" ;;
  debug)   SWIFT_FLAGS="-c debug" ;;
  *) echo "未知模式: $MODE（应为 release|debug）" >&2; exit 1 ;;
esac

ICON="assets/icon-1024.png"

generate_icon() {
  local icns="$1"
  if [ ! -f "$ICON" ]; then
    echo "缺少图标源 $ICON，无法生成更新器必需的应用图标" >&2
    exit 1
  fi
  local work
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' RETURN
  local iconset="$work/AppIcon.iconset"
  mkdir -p "$iconset"
  for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON" --out "$iconset/icon_${sz}x${sz}.png" >/dev/null
    double=$((sz * 2))
    sips -z "$double" "$double" "$ICON" --out "$iconset/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$iconset" -o "$icns"
}

assemble_app() {
  local app="$1" bin="$2" icns="$3"
  echo "==> 组装 $app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$bin" "$app/Contents/MacOS/SmartPDFPro"
  cp "swift/Info.plist" "$app/Contents/Info.plist"
  # 版本号单一来源：VERSION 文件覆盖 Info.plist 中的版本字段。
  local version
  version="$(tr -d '[:space:]' < swift/Sources/SmartPDFPro/Resources/VERSION)"
  case "$version" in
    ''|*[!0-9.]*) echo "VERSION 文件格式无效: $version" >&2; exit 1 ;;
  esac
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$app/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $version" "$app/Contents/Info.plist"
  if [ -f "$icns" ]; then
    cp "$icns" "$app/Contents/Resources/AppIcon.icns"
  fi
  find "$BIN_DIR" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
  plutil -lint "$app/Contents/Info.plist" >/dev/null
  codesign --force --deep --sign - "$app"
  codesign --verify --verbose=2 "$app"
}

ARCH="arm64"
echo "==> 构建 $MODE / $ARCH"
swift build $SWIFT_FLAGS --arch "$ARCH" --package-path swift
BIN_DIR="$(swift build $SWIFT_FLAGS --arch "$ARCH" --package-path swift --show-bin-path)"
ICNS="$BIN_DIR/AppIcon.icns"
generate_icon "$ICNS"
APP="dist/swift/$ARCH/SmartPDF Pro.app"
assemble_app "$APP" "$BIN_DIR/SmartPDFPro" "$ICNS"

if [ "$MODE" = release ]; then
  echo "==> 打包 release zip"
  mkdir -p dist/swift
  archive="dist/swift/SmartPDF-Pro-Swift-macOS-$ARCH.zip"
  # --norsrc 不生成 __MACOSX/._* AppleDouble 元数据；旧版安装器会把根部 __MACOSX 错判为应用目录外文件。
  ditto -c -k --norsrc --keepParent "$APP" "$archive"
  if unzip -Z1 "$archive" | grep -qE '^__MACOSX(/|$)'; then
    echo "发布归档不应包含 __MACOSX 元数据" >&2
    exit 1
  fi
  (cd dist/swift && shasum -a 256 "${archive##*/}" > "${archive##*/}.sha256")
  echo "$archive"
  echo "$archive.sha256"
fi

echo "==> 完成"
find dist/swift -maxdepth 4 -name 'SmartPDF Pro.app' -print
