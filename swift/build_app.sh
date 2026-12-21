#!/bin/bash
# 构建 Swift 版 SmartPDF Pro 的 macOS 应用包。
# 用法：./swift/build_app.sh [release|debug] [all|arm64|x86_64]
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-release}"
ARCH="${2:-all}"

case "$MODE" in
  release) SWIFT_FLAGS="-c release" ;;
  debug)   SWIFT_FLAGS="-c debug" ;;
  *) echo "未知模式: $MODE（应为 release|debug）" >&2; exit 1 ;;
esac

case "$ARCH" in
  arm64)  ARCHS="arm64" ;;
  x86_64) ARCHS="x86_64" ;;
  all)    ARCHS="arm64 x86_64" ;;
  *) echo "未知架构: $ARCH（应为 all|arm64|x86_64）" >&2; exit 1 ;;
esac

ICON="assets/icon-1024.png"

generate_icon() {
  local icns="$1"
  if [ ! -f "$ICON" ]; then
    echo "缺少图标源 $ICON，跳过图标生成" >&2
    return 0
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
  cp "swift/Sources/SmartPDFPro/Resources/Info.plist" "$app/Contents/Info.plist"
  if [ -f "$icns" ]; then
    cp "$icns" "$app/Contents/Resources/AppIcon.icns"
  fi
  find "$BIN_DIR" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
  plutil -lint "$app/Contents/Info.plist" >/dev/null
  codesign --force --deep --sign - "$app"
  codesign --verify --verbose=2 "$app"
}

for arch in $ARCHS; do
  echo "==> 构建 $MODE / $arch"
  swift build $SWIFT_FLAGS --arch "$arch" --package-path swift
  BIN_DIR="$(swift build $SWIFT_FLAGS --arch "$arch" --package-path swift --show-bin-path)"
  ICNS="$BIN_DIR/AppIcon.icns"
  generate_icon "$ICNS"
  case "$ARCH" in
    all)
      assemble_app "dist/swift/$arch/SmartPDF Pro.app" "$BIN_DIR/SmartPDFPro" "$ICNS"
      ;;
    *)
      assemble_app "dist/swift/SmartPDF Pro.app" "$BIN_DIR/SmartPDFPro" "$ICNS"
      ;;
  esac
done

if [ "$MODE" = release ]; then
  echo "==> 打包 release zip"
  mkdir -p dist/swift
  for arch in $ARCHS; do
    case "$ARCH" in
      all) app="dist/swift/$arch/SmartPDF Pro.app" ;;
      *)   app="dist/swift/SmartPDF Pro.app" ;;
    esac
    archive="dist/swift/SmartPDF-Pro-macOS-$arch.zip"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
    echo "$archive"
  done
fi

echo "==> 完成"
find dist/swift -maxdepth 4 -name 'SmartPDF Pro.app' -print
