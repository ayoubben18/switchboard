#!/bin/sh
# Builds Switchboard.app and installs it in /Applications.
set -e
cd "$(dirname "$0")"
rm -rf build && mkdir -p build/Switchboard.app/Contents/MacOS build/Switchboard.app/Contents/Resources build/AppIcon.iconset
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos14.0 Sources/Switchboard.swift -o build/Switchboard.app/Contents/MacOS/Switchboard
cp Resources/Info.plist build/Switchboard.app/Contents/
swift Resources/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o build/Switchboard.app/Contents/Resources/AppIcon.icns
codesign --force --sign - build/Switchboard.app
pkill -x Switchboard 2>/dev/null || true
rm -rf ~/Applications/Switchboard.app /Applications/Switchboard.app
cp -R build/Switchboard.app /Applications/
echo "Installed /Applications/Switchboard.app"
