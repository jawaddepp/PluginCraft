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
bundle_name="PhotoCraft PluginCraft Patcher.app"
# Format 2 ships the complete patched executable as one deterministic gzip member. It needs
# only the system gzip and bounded memory. Published format 1 (bsdiff) packages stay installable.
manifest_version=2
# These match PatchPayload in NativeHost/PatchResolver.swift.
maximum_executable=1073741824
maximum_payload=536870912
patcher_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$source_root/Info.plist")
patcher_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$source_root/Info.plist")

stock_editor="$stock_app/Contents/MacOS/PhotoCraft"
patched_editor="$patched_app/Contents/MacOS/PhotoCraft"
host="$patched_app/Contents/Frameworks/libPluginCraftHost.dylib"

[ -x /usr/bin/gzip ] || fail 'The release builder needs the system gzip.'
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
size() { /usr/bin/stat -f %z "$1"; }
payload="$resources/PhotoCraft.gz"
patched_size=$(size "$patched_editor")
[ "$patched_size" -gt 0 ] && [ "$patched_size" -le "$maximum_executable" ] ||
    fail 'The patched executable is empty or larger than 1 GiB.'
patched_sha=$(sha256 "$patched_editor")
printf '%s\n' 'Compressing the patched executable…'
# -n omits the name and time stamp, so the same executable always gives the same bytes.
/usr/bin/gzip -n -9 -c "$patched_editor" > "$payload"
# Verify independently of the compressor: one plain member, complete, exact size and digest.
payload_size=$(size "$payload")
[ "$payload_size" -le "$maximum_payload" ] &&
[ "$payload_size" -le $((patched_size + patched_size / 1024 + 65536)) ] ||
    fail 'The compressed executable exceeds the installer payload limit.'
[ "$(/usr/bin/head -c 4 "$payload" | /usr/bin/od -An -tx1 | tr -d ' \n')" = 1f8b0800 ] ||
    fail 'The compressed executable has an unexpected gzip header.'
/usr/bin/gzip -t "$payload"
/usr/bin/gzip -d -c "$payload" > "$work/reconstructed"
[ "$(size "$work/reconstructed")" = "$patched_size" ] &&
[ "$(sha256 "$work/reconstructed")" = "$patched_sha" ] &&
cmp "$patched_editor" "$work/reconstructed" ||
    fail 'Verifying the reconstructed executable failed.'
rm -f -- "$work/reconstructed"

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
  "patchedExecutableSHA256": "$patched_sha",
  "patchedExecutableSize": $patched_size,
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
