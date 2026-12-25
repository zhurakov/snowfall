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

codesign --force --deep --sign - "$APP" >/dev/null

# Package consumer-ready DMG (Snowfall.app + Applications shortcut) and ZIP
DMG_STAGE="$ROOT/build/dmg-stage"
DMG_OUT="$ROOT/build/Snowfall.dmg"
ZIP_OUT="$ROOT/build/Snowfall-macOS-universal.zip"
rm -rf "$DMG_STAGE" "$DMG_OUT" "$ZIP_OUT"
mkdir -p "$DMG_STAGE"
cp -R "$APP" "$DMG_STAGE/Snowfall.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -volname "Snowfall" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_OUT" >/dev/null
rm -rf "$DMG_STAGE"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_OUT"

echo "Built $APP"
echo "Packaged $DMG_OUT and $ZIP_OUT"
echo "Self-test:"
"$BIN" --self-test
