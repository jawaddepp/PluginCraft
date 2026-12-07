#!/bin/sh
set -eu

if [ "$#" -ne 4 ]; then
    printf 'Usage: %s stock-app patched-app patcher-executable output-directory\n' "$0" >&2
    exit 2
fi

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

source_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
stock_app=$1
patched_app=$2
patcher=$3
output=$4
bsdiff=${BSDIFF:-bsdiff}
bundle_name="PhotoCraft PluginCraft Patcher.app"
manifest_version=1
patcher_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source_root/Info.plist")
patcher_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$source_root/Info.plist")

stock_editor="$stock_app/Contents/MacOS/PhotoCraft"
patched_editor="$patched_app/Contents/MacOS/PhotoCraft"
host="$patched_app/Contents/Frameworks/libPluginCraftHost.dylib"

command -v "$bsdiff" >/dev/null 2>&1 ||
    fail 'The release builder needs bsdiff. Install it or set BSDIFF to its executable path.'
[ -x "$stock_editor" ] && [ -x "$patched_editor" ] && [ -x "$patcher" ] ||
    fail 'Provide the stock app, the patched app, and the compiled patcher executable.'
stock_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$stock_app/Contents/Info.plist")
printf '%s\n' "$stock_version" | LC_ALL=C /usr/bin/awk '/^[0-9]+\.[0-9]+\.[0-9]+$/ { valid = 1 } END { exit !valid }' ||
    fail 'The official PhotoCraft version is invalid.'
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$stock_app/Contents/Info.plist")" = ai.storyteller.photocraft ] &&
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$stock_app/Contents/Info.plist")" = PhotoCraft ] ||
    fail "Use the official PhotoCraft $stock_version macOS application."
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$patched_app/Contents/Info.plist")" = org.plugincraft.photocraft ] &&
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$patched_app/Contents/Info.plist")" = "$stock_version" ] ||
    fail "Build PluginCraft against PhotoCraft $stock_version."
/usr/bin/codesign --verify --strict \
    -R '=anchor apple generic and identifier "ai.storyteller.photocraft" and certificate leaf[subject.OU] = "DJ6XS33FX8"' "$stock_app"
/usr/bin/codesign --verify --deep --strict "$patched_app"
/usr/bin/lipo "$stock_editor" -verify_arch arm64
for executable in "$patched_editor" "$host" "$patcher"; do
    [ "$(/usr/bin/lipo -archs "$executable")" = arm64 ] ||
        fail "Expected an arm64 executable at $executable."
done

mkdir -p -- "$output"
destination="$output/$bundle_name"
[ ! -e "$destination" ] && [ ! -L "$destination" ] ||
    fail "The output already contains $bundle_name. Choose a new directory."
work=$(mktemp -d "$output/.plugincraft-patch.XXXXXXXX")
trap 'rm -rf -- "$work"' 0
trap 'exit 1' HUP INT TERM
bundle="$work/$bundle_name"
resources="$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/MacOS" "$resources/PanelRuntime"

sha256() { /usr/bin/shasum -a 256 "$1" | cut -d ' ' -f 1; }
printf '%s\n' 'Generating the binary delta…'
"$bsdiff" "$stock_editor" "$patched_editor" "$resources/PhotoCraft.bsdiff"
/usr/bin/bspatch "$stock_editor" "$work/reconstructed" "$resources/PhotoCraft.bsdiff"
cmp "$patched_editor" "$work/reconstructed" ||
    fail 'Verifying the reconstructed executable failed.'

cp "$patcher" "$bundle/Contents/MacOS/PluginCraftPatcher"
cp "$host" "$resources/"
cp "$patched_app/Contents/Resources/PanelRuntime/"*.js "$resources/PanelRuntime/"
cp "$source_root/NativeHost/launch-in-place.sh" "$resources/PluginCraftLaunch"
chmod +x "$resources/PluginCraftLaunch"
cp "$source_root/LICENSE" "$resources/LICENSE-PluginCraft"

cat > "$resources/PatchManifest.json" <<EOF
{
  "formatVersion": $manifest_version,
  "stockVersion": "$stock_version",
  "stockExecutableSHA256": "$(sha256 "$stock_editor")",
  "patchedExecutableSHA256": "$(sha256 "$patched_editor")",
  "architecture": "arm64"
}
EOF
cat > "$bundle/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleName</key><string>PhotoCraft PluginCraft Patcher</string>
    <key>CFBundleDisplayName</key><string>PhotoCraft PluginCraft Patcher</string>
    <key>CFBundleIdentifier</key><string>org.plugincraft.photocraft.patcher</string>
    <key>CFBundleExecutable</key><string>PluginCraftPatcher</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>$patcher_build</string>
    <key>CFBundleShortVersionString</key><string>$patcher_version</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
EOF
/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
mv -n "$bundle" "$output/"
[ ! -e "$bundle" ] || fail "The output already contains $bundle_name. Choose a new directory."
printf '%s\n' "$destination"
