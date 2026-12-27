#!/bin/bash
# Builds dist/LendScreen.app and a zip for Apple silicon and Intel.
#
# Optional, to avoid Gatekeeper warnings (needs an Apple Developer account):
#   SIGN_ID="Developer ID Application: …"  NOTARY_PROFILE=<notarytool keychain profile>
set -euo pipefail
cd "$(dirname "$0")"
VERSION="${VERSION:-1.0.0}"
APP=dist/LendScreen.app
mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources"
F=(-O -swift-version 5 -parse-as-library -suppress-warnings -import-objc-header Sources/VirtualDisplay.h)
swiftc "${F[@]}" -target arm64-apple-macos13.0 Sources/*.swift -o build/arm64 & a=$!
swiftc "${F[@]}" -target x86_64-apple-macos13.0 Sources/*.swift -o build/x86_64 & b=$!
(swift icon.swift build/icon.iconset && iconutil -c icns build/icon.iconset -o "$APP/Contents/Resources/icon.icns") & c=$!
wait $a; wait $b; wait $c
lipo -create build/arm64 build/x86_64 -output "$APP/Contents/MacOS/LendScreen"
strip -x "$APP/Contents/MacOS/LendScreen" 2>/dev/null
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>LendScreen</string>
<key>CFBundleExecutable</key><string>LendScreen</string>
<key>CFBundleIdentifier</key><string>io.github.amvaleh.lendscreen</string>
<key>CFBundleIconFile</key><string>icon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>LendScreen finds and connects to your other Mac on this network.</string>
<key>NSBonjourServices</key><array><string>_lendscreen._tcp</string><string>_lendscreen-pair._tcp</string></array>
</dict></plist>
P
if [ -n "${SIGN_ID:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
else
  codesign --force --options runtime --sign - "$APP"
fi
ditto -c -k --keepParent "$APP" dist/LendScreen.zip
if [ -n "${NOTARY_PROFILE:-}" ]; then
  xcrun notarytool submit dist/LendScreen.zip --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  ditto -c -k --keepParent "$APP" dist/LendScreen.zip
fi
echo "Built $APP and dist/LendScreen.zip ($VERSION)"
