#!/bin/bash
# Builds RingLight.app, installs it in ~/Applications and opens it.
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Swift isn't installed. Run: xcode-select --install"
  exit 1
fi

DEST="$HOME/Applications"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/RingLight.app"
mkdir -p "$APP/Contents/MacOS" "$DEST"

echo "Compiling..."
xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macosx13.0" \
  RingLight.swift -o "$APP/Contents/MacOS/RingLight"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>RingLight</string>
  <key>CFBundleIdentifier</key><string>net.sprylylabs.ringlight</string>
  <key>CFBundleName</key><string>RingLight</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"

# Replace any earlier build.
pkill -x RingLight 2>/dev/null && sleep 1 || true
rm -rf "$DEST/RingLight.app"
mv "$APP" "$DEST/RingLight.app"

echo "Checking the mic..."
"$DEST/RingLight.app/Contents/MacOS/RingLight" status || true

open "$DEST/RingLight.app"
echo "Installed in ~/Applications. Look for the mic icon in your menu bar."
