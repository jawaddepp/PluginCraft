#!/bin/sh
set -eu
cd "$(dirname "$0")"

app="$PWD/.build/PluginCraft.app"
mkdir -p "$app/Contents/MacOS"
/usr/bin/plutil -lint Info.plist
/bin/cp Info.plist "$app/Contents/Info.plist"
/usr/bin/xcrun swiftc -O -swift-version 6 -target "$(uname -m)-apple-macos13.0" Sources/*.swift -o "$app/Contents/MacOS/PluginCraft"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --strict "$app"
printf '%s\n' "$app"
