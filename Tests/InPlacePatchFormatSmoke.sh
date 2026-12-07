#!/bin/sh
# Installer payload formats on a disposable copy of the official app, through the command-line
# test build only: no app is launched and no window opens. The original stock app is only read.
#   format 2: every damaged package fails before the swap and leaves the copy byte-identical;
#             a valid package installs the exact executable and Restore works offline.
#   format 1: an optional published-style bsdiff package still installs and restores, including
#             a legacy installation that has no recorded original fingerprint.
set -eu

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
    printf 'Usage: %s stock-app format2-patcher-app [format1-patcher-app]\n' "$0" >&2
    exit 2
fi

original=$(CDPATH= cd -- "$1" && pwd -P)
patcher=$(CDPATH= cd -- "$2" && pwd -P)
legacy_patcher=
if [ "$#" -eq 3 ]; then legacy_patcher=$(CDPATH= cd -- "$3" && pwd -P); fi
source_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-format-smoke.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
target="$work/PhotoCraft.app"
stock_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$original/Contents/Info.plist")
backup_dir="$work/.PhotoCraft.app.plugincraft-backup"
if [ "$stock_version" != 0.23.1 ]; then backup_dir="$backup_dir-v$stock_version"; fi
requirement='=anchor apple generic and identifier "ai.storyteller.photocraft" and certificate leaf[subject.OU] = "DJ6XS33FX8"'

fail() { printf '%s\n' "$*" >&2; exit 1; }
sha256() { /usr/bin/shasum -a 256 "$1" | cut -d ' ' -f 1; }
manifest_value() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1/PatchManifest.json" "$2"; }

/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -D PATCHER_TESTING \
    "$source_root/NativeHost/InPlacePatcher.swift" "$source_root/NativeHost/PatchResolver.swift" -lz -o "$work/PatcherTest"
/usr/bin/codesign --verify --strict -R "$requirement" "$original"
/usr/bin/codesign --verify --deep --strict "$patcher"
resources="$patcher/Contents/Resources"
[ "$(manifest_value "$resources" formatVersion)" = 2 ] || fail 'The second argument must be a format 2 patcher.'
[ -f "$resources/PhotoCraft.gz" ] && [ ! -e "$resources/PhotoCraft.bsdiff" ] || fail 'The format 2 patcher has the wrong payload.'
[ "$(manifest_value "$resources" stockExecutableSHA256)" = "$(sha256 "$original/Contents/MacOS/PhotoCraft")" ] ||
    fail 'The format 2 patcher was built for a different official executable.'

/usr/bin/ditto "$original" "$target"

# The copy is exactly the official app, signed, with no backup or abandoned stage beside it.
assert_untouched() {
    diff -qr "$original" "$target" || fail "$1 changed the app."
    /usr/bin/codesign --verify --strict -R "$requirement" "$target"
    [ ! -e "$backup_dir" ] || fail "$1 left a backup."
    if /bin/ls -A "$work" | /usr/bin/grep -q 'plugincraft-stage-'; then fail "$1 left a staging directory."; fi
}

# Each damaged package is a clone of the valid one with one change.
variant() {
    rm -rf -- "$work/bad"
    /bin/cp -cR "$resources" "$work/bad"
    chmod -R u+w "$work/bad"
}
edit_manifest() {
    python3 -I - "$work/bad/PatchManifest.json" "$1" <<'PY'
import json, sys
path, change = sys.argv[1:]
text = open(path).read()
manifest = json.loads(text)
size = manifest["patchedExecutableSize"]
if change == "size+1":
    manifest["patchedExecutableSize"] = size + 1
elif change == "size-1":
    manifest["patchedExecutableSize"] = size - 1
elif change == "digest":
    manifest["patchedExecutableSHA256"] = "0" * 64
elif change == "stock":
    manifest["stockExecutableSHA256"] = "1" * 64
elif change == "format1":
    manifest["formatVersion"] = 1
    del manifest["patchedExecutableSize"]
elif change == "bool-size":
    manifest["patchedExecutableSize"] = True
elif change == "string-size":
    manifest["patchedExecutableSize"] = str(size)
elif change == "huge-size":
    manifest["patchedExecutableSize"] = (1 << 30) + 1
elif change == "no-size":
    del manifest["patchedExecutableSize"]
else:
    raise SystemExit(change)
open(path, "w").write(json.dumps(manifest))
PY
}
edit_payload() {
    python3 -I - "$work/bad/PhotoCraft.gz" "$1" <<'PY'
import os, sys
path, change = sys.argv[1:]
size = os.path.getsize(path)
with open(path, "r+b") as payload:
    if change == "truncate":
        payload.truncate(size // 2)
    elif change == "drop-last":
        payload.truncate(size - 1)
    elif change == "corrupt":
        payload.seek(size // 2); byte = payload.read(1); payload.seek(size // 2); payload.write(bytes([byte[0] ^ 0x55]))
    elif change == "trailing":
        payload.seek(0, 2); payload.write(b"\0")
    elif change == "second-member":
        payload.seek(0, 2); payload.write(bytes.fromhex("1f8b080000000000000303000000000000000000"))
    elif change == "header-name":
        payload.seek(3); payload.write(b"\x08")
    else:
        raise SystemExit(change)
PY
}
reject() {
    label=$1
    if "$work/PatcherTest" apply "$target" "$work/bad" > "$work/error.log" 2>&1; then
        fail "A damaged format 2 package was accepted: $label"
    fi
    assert_untouched "Rejected package ($label)"
    printf 'rejected before the swap: %s (%s)\n' "$label" "$(tr '\n' ' ' < "$work/error.log")"
}

for change in truncate drop-last corrupt trailing second-member header-name; do
    variant; edit_payload "$change"; reject "payload $change"
done
for change in size+1 size-1 digest stock format1 bool-size string-size huge-size no-size; do
    variant; edit_manifest "$change"; reject "manifest $change"
done
variant; printf 'BSDIFF40 own placeholder\n' > "$work/bad/PhotoCraft.bsdiff"; reject 'both payloads'
variant; rm "$work/bad/PhotoCraft.gz"; reject 'missing payload'
variant; rm "$work/bad/PhotoCraft.gz"; ln -s "$resources/PhotoCraft.gz" "$work/bad/PhotoCraft.gz"; reject 'payload symbolic link'
rm -rf -- "$work/bad"

/usr/bin/time -l "$work/PatcherTest" apply "$target" "$resources" 2> "$work/apply-time.log" ||
    { cat "$work/apply-time.log" >&2; fail 'The valid format 2 package failed.'; }
[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$target/Contents/Info.plist")" = PluginCraftLaunch ]
[ "$(/usr/libexec/PlistBuddy -c 'Print :PluginCraftOriginalExecutableSHA256' "$target/Contents/Info.plist")" = "$(sha256 "$original/Contents/MacOS/PhotoCraft")" ]
[ "$(sha256 "$target/Contents/MacOS/PhotoCraft")" = "$(manifest_value "$resources" patchedExecutableSHA256)" ] ||
    fail 'The installed executable differs from the verified patched executable.'
[ "$(/usr/bin/stat -f %z "$target/Contents/MacOS/PhotoCraft")" = "$(manifest_value "$resources" patchedExecutableSize)" ]
[ "$(/usr/bin/stat -f %Lp "$target/Contents/MacOS/PhotoCraft")" = 755 ]
/usr/bin/codesign --verify --deep --strict "$target"
/usr/bin/codesign --verify --strict -R "$requirement" "$backup_dir/PhotoCraft.app"
diff -qr "$original" "$backup_dir/PhotoCraft.app"
cmp "$original/Contents/MacOS/photocraft-cli" "$target/Contents/MacOS/photocraft-cli"
if /bin/ls -A "$work" | /usr/bin/grep -q 'plugincraft-stage-'; then fail 'Apply left a staging directory.'; fi
printf 'format 2 apply: %s s; largest process peak RSS (includes system codesign) %s bytes\n' \
    "$(awk '/ real/ { print $1 }' "$work/apply-time.log")" "$(awk '/maximum resident set size/ { print $1 }' "$work/apply-time.log")"

# Restore needs neither a payload nor the network.
"$work/PatcherTest" restore-any "$target"
assert_untouched 'Restore after format 2'
printf '%s\n' 'format 2: damaged packages rejected before the swap; valid package installed; offline Restore returned the exact signed original.'

if [ -n "$legacy_patcher" ]; then
    legacy="$legacy_patcher/Contents/Resources"
    [ "$(manifest_value "$legacy" formatVersion)" = 1 ] && [ -f "$legacy/PhotoCraft.bsdiff" ] ||
        fail 'The third argument must be a format 1 patcher.'
    /usr/bin/time -l "$work/PatcherTest" apply "$target" "$legacy" 2> "$work/legacy-time.log" ||
        { cat "$work/legacy-time.log" >&2; fail 'The format 1 package failed.'; }
    [ "$(sha256 "$target/Contents/MacOS/PhotoCraft")" = "$(manifest_value "$legacy" patchedExecutableSHA256)" ]
    /usr/bin/codesign --verify --deep --strict "$target"
    diff -qr "$original" "$backup_dir/PhotoCraft.app"
    printf 'format 1 apply: %s s; largest process peak RSS (includes system bspatch, codesign) %s bytes\n' \
        "$(awk '/ real/ { print $1 }' "$work/legacy-time.log")" "$(awk '/maximum resident set size/ { print $1 }' "$work/legacy-time.log")"
    "$work/PatcherTest" restore-any "$target"
    assert_untouched 'Restore after format 1'
    # Installations made by older patchers carry no original fingerprint; Restore verifies the signed backup.
    "$work/PatcherTest" apply "$target" "$legacy"
    /usr/libexec/PlistBuddy -c 'Delete :PluginCraftOriginalExecutableSHA256' "$target/Contents/Info.plist"
    /usr/bin/codesign --force --sign - "$target"
    "$work/PatcherTest" restore-any "$target"
    assert_untouched 'Restore of a legacy installation'
    printf '%s\n' 'format 1: published-style bsdiff package installed and restored offline, including a legacy installation.'
fi
