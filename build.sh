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

xattr -cr "$APP"
codesign --force --deep --sign - "$APP" >/dev/null

# Package custom-styled Retina DMG (Snowfall -> arrow -> Applications, zero clutter) and Universal ZIP
DMG_OUT="$ROOT/build/Snowfall.dmg"
ZIP_OUT="$ROOT/build/Snowfall-macOS-universal.zip"
rm -f "$DMG_OUT" "$ZIP_OUT"
"$BIN" --build-dmg "$APP" "$DMG_OUT"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_OUT"

echo "Built $APP"
echo "Packaged $DMG_OUT and $ZIP_OUT"
echo "Self-test:"
"$BIN" --self-test
