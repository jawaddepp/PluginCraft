#!/bin/sh
set -eu
cd "$(dirname "$0")"

app="$PWD/.build/PluginCraft.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers"
/usr/bin/plutil -lint Info.plist
/bin/cp Info.plist "$app/Contents/Info.plist"
target="$(uname -m)-apple-macos13.0"
/usr/bin/xcrun swiftc -O -swift-version 6 -target "$target" Shared/UXPWire.swift UXPWorker/main.swift -o "$app/Contents/Helpers/PluginCraftUXPWorker"
/usr/bin/xcrun swiftc -O -swift-version 6 -target "$target" Shared/UXPWire.swift Sources/*.swift -o "$app/Contents/MacOS/PluginCraft"
/usr/bin/codesign --force --sign - "$app/Contents/Helpers/PluginCraftUXPWorker"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
printf '%s\n' "$app"
