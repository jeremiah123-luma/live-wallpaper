#!/bin/bash
# Builds "Live Wallpaper.app" (Apple Silicon + Intel, macOS 13 or later) and a zip for GitHub Releases.
# usage: tools/build-app.sh [version]
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-$(cat "$ROOT/VERSION")}"
OUT="$ROOT/dist"; APP="$OUT/Live Wallpaper.app"; TMP="$(mktemp -d)"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target arm64-apple-macos13 "$ROOT/src/main.swift" -o "$TMP/arm"
swiftc -O -target x86_64-apple-macos13 "$ROOT/src/main.swift" -o "$TMP/x86"
lipo -create "$TMP/arm" "$TMP/x86" -output "$APP/Contents/MacOS/Live Wallpaper"

# icon
mkdir -p "$TMP/i.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$ROOT/assets/icon-1024.png" --out "$TMP/i.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$ROOT/assets/icon-1024.png" --out "$TMP/i.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/i.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/catalog.json" "$APP/Contents/Resources/catalog.json"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Live Wallpaper</string>
<key>CFBundleDisplayName</key><string>Live Wallpaper</string>
<key>CFBundleIdentifier</key><string>com.jeremiahsleman.livewallpaper</string>
<key>CFBundleExecutable</key><string>Live Wallpaper</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>LSApplicationCategoryType</key><string>public.app-category.lifestyle</string>
<key>NSHumanReadableCopyright</key><string>Code MIT. Art by Lukyan Art, shared with permission.</string>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP"
"$APP/Contents/MacOS/Live Wallpaper" --selftest | tail -1 | grep -q "ALL PASSED" || { echo "self-test failed:"; "$APP/Contents/MacOS/Live Wallpaper" --selftest | grep -v PASS; exit 1; }
rm -rf "$TMP"
# Fixed names, so https://github.com/<repo>/releases/latest/download/LiveWallpaper.dmg always gets the newest one.
cd "$OUT" && rm -f LiveWallpaper.zip LiveWallpaper.dmg
ditto -c -k --keepParent "Live Wallpaper.app" LiveWallpaper.zip
# a disk image with the app next to an Applications shortcut: open it, drag, done
STAGE="$(mktemp -d)"; cp -R "Live Wallpaper.app" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "Live Wallpaper" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov LiveWallpaper.dmg
rm -rf "$STAGE"
shasum -a 256 LiveWallpaper.dmg LiveWallpaper.zip
echo "built $APP"
