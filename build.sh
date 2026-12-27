#!/bin/bash
set -e
cd "$(dirname "$0")"
APP=SkyPort.app
rm -rf "$APP"
BIN="$(mktemp -d)/SkyPort"
xcrun swiftc -parse-as-library -swift-version 5 -O \
  -target arm64-apple-macos14.0 SkyPort.swift Features.swift Open.swift Net.swift -o "$BIN"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/SkyPort"
SET="$(mktemp -d)/icon.iconset"
mkdir -p "$SET" "$APP/Contents/Resources"
for s in 16 32 128 256 512; do
  sips -z $s $s icon.png --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) icon.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o "$APP/Contents/Resources/icon.icns"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SkyPort</string>
<key>CFBundleIdentifier</key><string>local.skyport</string>
<key>CFBundleIconFile</key><string>icon</string>
<key>CFBundleName</key><string>SkyPort</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$APP"
echo "Готово: $APP"
open "$APP"
