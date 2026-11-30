#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    printf 'Usage: %s stock-app patcher-app\n' "$0" >&2
    exit 2
fi

original=$(CDPATH= cd -- "$1" && pwd -P)
patcher=$(CDPATH= cd -- "$2" && pwd -P)
resources="$patcher/Contents/Resources"
source_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-smoke.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
target="$work/PhotoCraft.app"
backup="$work/.PhotoCraft.app.plugincraft-backup/PhotoCraft.app"

/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -D PATCHER_TESTING \
    "$source_root/NativeHost/InPlacePatcher.swift" -o "$work/PatcherTest"
/usr/bin/codesign --verify --deep --strict "$patcher"
/usr/bin/ditto "$original" "$target"
mkdir "$work/IncompletePatch"
cp "$resources/PatchManifest.json" "$work/IncompletePatch/"

if "$work/PatcherTest" apply "$target" "$work/IncompletePatch" > "$work/error.log" 2>&1; then
    printf '%s\n' 'An incomplete patch was accepted.' >&2
    exit 1
fi
test ! -e "$backup"
diff -qr "$original" "$target"
/usr/bin/codesign --verify --deep --strict "$target"

"$work/PatcherTest" apply "$target" "$resources"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist")" = ai.storyteller.photocraft
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$target/Contents/Info.plist")" = PluginCraftLaunch
/usr/bin/codesign --verify --deep --strict "$target"
/usr/bin/codesign --verify --deep --strict "$backup"
cmp "$original/Contents/MacOS/photocraft-cli" "$target/Contents/MacOS/photocraft-cli"
diff -qr "$original" "$backup"
"$source_root/Tests/PhotoCraftBridgeSmoke.sh" "$target/Contents/MacOS/PhotoCraft"

"$work/PatcherTest" restore "$target" "$resources"
test ! -e "$backup"
diff -qr "$original" "$target"
/usr/bin/codesign --verify --deep --strict "$target"
printf '%s\n' 'The in-place patch preserved the stock backup and restored the signed original.'
