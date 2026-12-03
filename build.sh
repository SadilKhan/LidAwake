#!/bin/sh
# Builds LidAwake.app next to this script.
set -e
cd "$(dirname "$0")"
APP=LidAwake.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O main.swift Watch.swift SettingsView.swift -o "$APP/Contents/MacOS/LidAwake" \
  -framework Cocoa -framework IOKit -framework SwiftUI -framework ServiceManagement
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>LidAwake</string>
  <key>CFBundleDisplayName</key><string>LidAwake</string>
  <key>CFBundleIdentifier</key><string>local.lidawake</string>
  <key>CFBundleExecutable</key><string>LidAwake</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>Keeps your Mac awake with the lid closed.</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"
