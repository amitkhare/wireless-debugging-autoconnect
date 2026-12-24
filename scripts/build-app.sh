#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/ADB Bridge.app"

cd "$ROOT_DIR"
UNIVERSAL_DIR="$ROOT_DIR/.build/universal"
mkdir -p "$UNIVERSAL_DIR"

for MAC_ARCH in arm64 x86_64; do
    MAC_TARGET="$MAC_ARCH-apple-macosx13.0"
    swift build \
      --triple "$MAC_TARGET" \
      --cache-path "$ROOT_DIR/.build/swiftpm-cache-$MAC_ARCH" \
      --scratch-path "$ROOT_DIR/.build/scratch-$MAC_ARCH" \
      -c release

    BIN_DIR="$(swift build \
      --triple "$MAC_TARGET" \
      --cache-path "$ROOT_DIR/.build/swiftpm-cache-$MAC_ARCH" \
      --scratch-path "$ROOT_DIR/.build/scratch-$MAC_ARCH" \
      -c release \
      --show-bin-path)"
    cp "$BIN_DIR/ADBBridge" "$UNIVERSAL_DIR/ADBBridge-$MAC_ARCH"
done

lipo -create \
  "$UNIVERSAL_DIR/ADBBridge-arm64" \
  "$UNIVERSAL_DIR/ADBBridge-x86_64" \
  -output "$UNIVERSAL_DIR/ADBBridge"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$UNIVERSAL_DIR/ADBBridge" "$APP_DIR/Contents/MacOS/ADBBridge"
cp "Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$APP_DIR/Contents/MacOS/ADBBridge"

codesign --force --deep --sign - "$APP_DIR" >/dev/null
echo "Built: $APP_DIR"
