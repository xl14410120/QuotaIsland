#!/bin/zsh
# QuotaIsland 构建脚本
# 用途：把 Objective-C + AppKit 源码编译成 macOS .app bundle。
# 本机 Swift 6.0.3 / CLT 16.2 组合下 SwiftUI/AppKit 模块编译失败，
# 因此走 clang。CommandLineTools 已足够，不需要安装 Xcode。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist/QuotaIsland.app"
BIN="$DIST/Contents/MacOS/QuotaIsland"
SDK="$(xcrun --sdk macosx --show-sdk-path)"

rm -rf "$DIST"
mkdir -p "$DIST/Contents/MacOS" "$DIST/Contents/Resources"
cp "$ROOT/Info.plist" "$DIST/Contents/Info.plist"
printf 'APPL????' > "$DIST/Contents/PkgInfo"
# v1.5.4：装进 /Applications 后访达可见、可双击启动；运行时为 LSUIElement
# 菜单栏应用，不显示 Dock 图标。图标留白多、主体小，避免显得笨重。
cp "$ROOT/AppIcon.icns" "$DIST/Contents/Resources/AppIcon.icns"
# v1.6.9d：方案 B 毛玻璃背景位图，由 quota-island-frosted-glass-real.html
# 的 .v-frosted .glass-fx 离屏烘出（去内容层），1x / 2x 保证 Retina 1:1。
cp "$ROOT/Resources/frosted-bg.png" "$ROOT/Resources/frosted-bg@2x.png" \
   "$DIST/Contents/Resources/"
# v1.5：只读凭据导入器随 App 一起打包。必须由定制 Electron 以
# ELECTRON_RUN_AS_NODE=1 运行，因此脚本与解密运行时都放 Resources。
cp "$ROOT/scripts/wb-credentials.cjs" "$DIST/Contents/Resources/"
mkdir -p "$DIST/Contents/Resources/lib"
cp "$ROOT/scripts/lib/wb-at-rest.cjs" "$ROOT/scripts/lib/rolldown-runtime.js" \
   "$DIST/Contents/Resources/lib/"

clang -fobjc-arc -Os -Wall \
  -isysroot "$SDK" \
  -mmacosx-version-min=14.0 \
  -arch arm64 \
  -framework Cocoa \
  -framework Foundation \
  -framework Security \
  -framework ServiceManagement \
  -framework CoreGraphics \
  -framework WebKit \
  -lsqlite3 \
  -I "$ROOT/App" \
  -o "$BIN" \
  "$ROOT/App/main.m" \
  "$ROOT/App/QIGeometry.m" \
  "$ROOT/App/QIWbIpc.m" \
  "$ROOT/App/QIWBCredentials.m" \
  "$ROOT/App/QIStore.m" \
  "$ROOT/App/QIQoderWeb.m" \
  "$ROOT/App/QIQoderSSO.m" \
  "$ROOT/App/QITraeWeb.m" \
  "$ROOT/App/QIQuWorkWeb.m" \
  "$ROOT/App/QIMiniMaxWeb.m" \
  "$ROOT/App/QIMonkeyCodeWeb.m" \
  "$ROOT/App/QIQoderIntlWeb.m" \
  "$ROOT/App/QITeleAgentWeb.m" \
  "$ROOT/App/QIPanelView.m" \
  "$ROOT/App/QIKeychain.m" \
  "$ROOT/App/QILaunchAtLogin.m" \
  "$ROOT/App/QIStatusWindow.m" \
  "$ROOT/App/QIAppDelegate.m"

chmod +x "$BIN"
codesign --force --sign - "$DIST" >/dev/null
xattr -dr com.apple.quarantine "$DIST" 2>/dev/null || true

echo "Built: $DIST"
ls -lh "$BIN"
