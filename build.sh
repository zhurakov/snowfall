#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/Snowfall.app"
MACOS="$APP/Contents/MacOS"
RES="$APP/Contents/Resources"
BIN="$MACOS/Snowfall"
ICONSET="$ROOT/build/AppIcon.iconset"

rm -rf "$APP" "$ICONSET"
mkdir -p "$MACOS" "$RES"

cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"

COMMON_FLAGS=(
  -O
  -whole-module-optimization
  -framework AppKit
  -framework QuartzCore
  -framework Metal
  -framework CoreGraphics
  -framework ImageIO
  -framework UniformTypeIdentifiers
)

swiftc "${COMMON_FLAGS[@]}" -target arm64-apple-macosx14.0 -o "$BIN.arm64" "$ROOT"/Sources/*.swift
swiftc "${COMMON_FLAGS[@]}" -target x86_64-apple-macosx14.0 -o "$BIN.x86_64" "$ROOT"/Sources/*.swift
lipo -create -output "$BIN" "$BIN.arm64" "$BIN.x86_64"
rm -f "$BIN.arm64" "$BIN.x86_64"

chmod +x "$BIN"

"$BIN" --generate-iconset "$ICONSET"
iconutil -c icns "$ICONSET" -o "$RES/AppIcon.icns"
rm -rf "$ICONSET"

codesign --force --sign - "$APP" >/dev/null

echo "Built $APP"
echo "Self-test:"
"$BIN" --self-test
