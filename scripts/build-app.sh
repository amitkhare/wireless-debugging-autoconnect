#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/ADB Bridge.app"

cd "$ROOT_DIR"
swift build \
  --cache-path "$ROOT_DIR/.build/swiftpm-cache" \
  --scratch-path "$ROOT_DIR/.build/scratch" \
  -c release

BIN_DIR="$(swift build \
  --cache-path "$ROOT_DIR/.build/swiftpm-cache" \
  --scratch-path "$ROOT_DIR/.build/scratch" \
  -c release \
  --show-bin-path)"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_DIR/ADBBridge" "$APP_DIR/Contents/MacOS/ADBBridge"
cp "Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
if [[ -d "$ROOT_DIR/scrcpy" ]]; then
    cp -R "$ROOT_DIR/scrcpy" "$APP_DIR/Contents/Resources/scrcpy"
elif [[ -d "$ROOT_DIR/wireless-adb-autoconnect/ADB Bridge.app/Contents/Resources/scrcpy" ]]; then
    cp -R "$ROOT_DIR/wireless-adb-autoconnect/ADB Bridge.app/Contents/Resources/scrcpy" "$APP_DIR/Contents/Resources/scrcpy"
fi
chmod +x "$APP_DIR/Contents/MacOS/ADBBridge"

codesign --force --deep --sign - "$APP_DIR" >/dev/null
echo "Built: $APP_DIR"
