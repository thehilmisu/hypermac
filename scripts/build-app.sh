#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="release"
if [[ "${1:-}" == "--debug" ]]; then
  CONFIG="debug"
fi

echo "==> Building HyperMac & hypermacctl ($CONFIG)..."
cd "$ROOT_DIR"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/hypermac-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/hypermac-swiftpm-cache}"
swift build --disable-sandbox --cache-path /tmp/hypermac-spm-cache -Xswiftc -module-cache-path -Xswiftc "$CLANG_MODULE_CACHE_PATH" -c "$CONFIG"

BIN_DIR="$(swift build --disable-sandbox --cache-path /tmp/hypermac-spm-cache -c "$CONFIG" --show-bin-path)"
APP_DIR="$ROOT_DIR/dist/HyperMac.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_DIR/HyperMac" "$MACOS_DIR/HyperMac"
cp "$BIN_DIR/hypermacctl" "$MACOS_DIR/hypermacctl"
chmod +x "$MACOS_DIR/HyperMac" "$MACOS_DIR/hypermacctl"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>HyperMac</string>
    <key>CFBundleExecutable</key>
    <string>HyperMac</string>
    <key>CFBundleIdentifier</key>
    <string>com.hypermac.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>HyperMac</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>HyperMac uses Accessibility to tile windows dynamically at 120 Hz and intercept Left-Option Omarchy keybinds with SIP enabled.</string>
</dict>
</plist>
PLIST

# Detect a stable local signing certificate so macOS TCC Accessibility persists across rebuilds.
SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/"HyperMac Local Dev"|"Apple Development:/ { print $2; exit }' || true)"

if [[ -n "$SIGN_ID" ]]; then
  echo "==> Signing HyperMac.app with persistent local identity: $SIGN_ID"
  codesign --force --deep --sign "$SIGN_ID" --identifier "com.hypermac.app" "$APP_DIR"
else
  echo "==> Signing HyperMac.app with deterministic bundle identifier (com.hypermac.app)"
  echo "    (Tip: Create a self-signed 'HyperMac Local Dev' Code Signing cert in Keychain Access to persist TCC Accessibility across rebuilds.)"
  codesign --force --deep --sign - --identifier "com.hypermac.app" "$APP_DIR"
fi

mkdir -p "$ROOT_DIR/dist/bin"
ln -sf "$MACOS_DIR/hypermacctl" "$ROOT_DIR/dist/bin/hypermacctl"

echo "==> Built successfully:"
echo "    App Bundle : $APP_DIR"
echo "    CLI Binary : $ROOT_DIR/dist/bin/hypermacctl"
