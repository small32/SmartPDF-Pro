#!/bin/bash
# 统一测试入口：优先使用当前工具链的 Swift Testing。
# 只有 Command Line Tools（不含 XCTest）时，需要显式告诉 swiftc 宏插件所在目录。
set -euo pipefail
cd "$(dirname "$0")/.."

DEV="$(xcode-select -p 2>/dev/null || true)"
if [ -d "$DEV/Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework" ]; then
  exec swift test --package-path swift "$@"
fi

SWIFT_BIN="$(xcrun --find swift 2>/dev/null || true)"
if [ -n "$SWIFT_BIN" ]; then
  SWIFT_REAL="$(cd "$(dirname "$SWIFT_BIN")" && pwd -P)/$(basename "$SWIFT_BIN")"
  TOOLCHAIN="$(cd "$(dirname "$SWIFT_REAL")/.." && pwd -P)"
  PLUGIN_DIR="$TOOLCHAIN/lib/swift/host/plugins/testing"
  if [ -f "$PLUGIN_DIR/libTestingMacros.dylib" ]; then
    exec swift test --package-path swift -Xswiftc -plugin-path -Xswiftc "$PLUGIN_DIR" "$@"
  fi
fi

exec swift test --package-path swift "$@"
