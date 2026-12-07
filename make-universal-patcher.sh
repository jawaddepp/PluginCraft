#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -ne 2 ] || [ ! -x "$1" ]; then
    printf '%s\n' 'Usage: ./make-universal-patcher.sh patcher-executable output-directory' >&2
    exit 2
fi
patcher=$1
output=$2
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
bundle="$output/PhotoCraft PluginCraft Patcher.app"
[ ! -e "$bundle" ] && [ ! -L "$bundle" ] || { printf '%s\n' 'Choose a new output directory.' >&2; exit 1; }
/usr/bin/lipo -verify_arch arm64 "$patcher"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp "$patcher" "$bundle/Contents/MacOS/PluginCraftPatcher"
cp LICENSE "$bundle/Contents/Resources/LICENSE-PluginCraft"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>PhotoCraft PluginCraft Patcher</string>
  <key>CFBundleDisplayName</key><string>PhotoCraft PluginCraft Patcher</string>
  <key>CFBundleIdentifier</key><string>org.plugincraft.patcher</string>
  <key>CFBundleExecutable</key><string>PluginCraftPatcher</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$bundle/Contents/MacOS/PluginCraftPatcher"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
printf '%s\n' "$bundle"
