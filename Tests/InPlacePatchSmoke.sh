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
paused=
stop_paused() {
    if [ -n "$paused" ]; then
        kill -KILL "$paused" 2>/dev/null || :
        wait "$paused" 2>/dev/null || :
        paused=
    fi
}
trap 'stop_paused; rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
target="$work/PhotoCraft.app"
legacy_backup="$work/.PhotoCraft.app.plugincraft-backup"
stock_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$original/Contents/Info.plist")
backup_dir=$legacy_backup
if [ "$stock_version" != 0.23.1 ]; then
    backup_dir="${legacy_backup}-v$stock_version"
fi
backup="$backup_dir/PhotoCraft.app"

wait_for_pause() {
    attempt=0
    while [ "$attempt" -lt 500 ]; do
        state=$(/bin/ps -p "$paused" -o stat=) || break
        case "$state" in *T*) return 0 ;; esac
        attempt=$((attempt + 1))
        sleep 0.1
    done
    cat "$work/paused.log" >&2
    printf '%s\n' 'The patcher did not reach the requested transaction boundary.' >&2
    return 1
}

/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -D PATCHER_TESTING \
    "$source_root/NativeHost/InPlacePatcher.swift" "$source_root/NativeHost/PatchResolver.swift" -lz -o "$work/PatcherTest"
/usr/bin/codesign --verify --deep --strict "$patcher"
# Remote extraction deliberately has private modes. Exercise that delivery path
# through the same installer, then verify the installed shared app is readable.
private_resources="$work/private-resources"
/usr/bin/ditto --norsrc --noextattr --noacl "$resources" "$private_resources"
python3 - "$private_resources" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
for path in [root, *root.rglob('*')]:
    assert not path.is_symlink(), path
    path.chmod(0o700 if path.is_dir() else 0o600)
PY
resources=$private_resources
/usr/bin/ditto "$original" "$target"
if [ "$backup_dir" != "$legacy_backup" ]; then
    mkdir -m 700 "$legacy_backup"
    (umask 077; touch "$legacy_backup/.plugincraft-transaction")
    if [ -n "${PLUGINCRAFT_TEST_LEGACY_STOCK:-}" ]; then
        /usr/bin/ditto "$PLUGINCRAFT_TEST_LEGACY_STOCK" "$legacy_backup/PhotoCraft.app"
    else
        mkdir "$legacy_backup/PhotoCraft.app"
        printf '%s\n' 'Previous stock app' > "$legacy_backup/PhotoCraft.app/keep"
    fi
fi

check_previous_backup() {
    if [ "$backup_dir" = "$legacy_backup" ]; then return; fi
    test -f "$legacy_backup/.plugincraft-transaction"
    if [ -n "${PLUGINCRAFT_TEST_LEGACY_STOCK:-}" ]; then
        diff -qr "$PLUGINCRAFT_TEST_LEGACY_STOCK" "$legacy_backup/PhotoCraft.app"
    else
        test "$(cat "$legacy_backup/PhotoCraft.app/keep")" = 'Previous stock app'
    fi
}
mkdir "$work/IncompletePatch"
cp "$resources/PatchManifest.json" "$work/IncompletePatch/"

if "$work/PatcherTest" apply "$target" "$work/IncompletePatch" > "$work/error.log" 2>&1; then
    printf '%s\n' 'An incomplete patch was accepted.' >&2
    exit 1
fi
test ! -e "$backup"
diff -qr "$original" "$target"
/usr/bin/codesign --verify --deep --strict "$target"

mkdir -m 700 "$backup_dir"
mkdir "$backup"
printf '%s\n' 'Unrecognized backup contents' > "$backup/keep"
if "$work/PatcherTest" apply "$target" "$resources" > "$work/error.log" 2>&1; then
    printf '%s\n' 'An unrecognized backup was replaced.' >&2
    exit 1
fi
test -f "$backup/keep"
rm -rf -- "$backup_dir"

stage="$work/.PhotoCraft.app.plugincraft-stage-00000000-0000-0000-0000-000000000000"
mkdir -m 700 "$stage"
(umask 077; touch "$stage/.plugincraft-transaction")
mkdir "$stage/PhotoCraft.app"
PLUGINCRAFT_TEST_PAUSE=before-apply-swap \
    "$work/PatcherTest" apply "$target" "$resources" > "$work/paused.log" 2>&1 &
paused=$!
wait_for_pause
test ! -e "$stage"
diff -qr "$original" "$target"
for operation in apply restore; do
    if "$work/PatcherTest" "$operation" "$target" "$resources" > "$work/error.log" 2>&1; then
        printf 'Concurrent %s was accepted.\n' "$operation" >&2
        exit 1
    fi
    /usr/bin/grep -Fq 'already patching or restoring' "$work/error.log"
done
stop_paused

"$work/PatcherTest" apply "$target" "$resources"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist")" = ai.storyteller.photocraft
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$target/Contents/Info.plist")" = PluginCraftLaunch
/usr/bin/codesign --verify --deep --strict "$target"
python3 - "$target" <<'PY'
from pathlib import Path
import stat
import sys
app = Path(sys.argv[1])
for path in [app / 'Contents/Frameworks', app / 'Contents/Resources/PanelRuntime']:
    assert stat.S_IMODE(path.stat().st_mode) == 0o755, path
for path in [app / 'Contents/Frameworks/libPluginCraftHost.dylib', app / 'Contents/Resources/LICENSE-PluginCraft',
             *(app / 'Contents/Resources/PanelRuntime').iterdir()]:
    assert stat.S_IMODE(path.stat().st_mode) == 0o644, path
assert stat.S_IMODE((app / 'Contents/MacOS/PluginCraftLaunch').stat().st_mode) == 0o755
print('Private downloaded resources installed with public app read/search permissions.')
PY
/usr/bin/codesign --verify --deep --strict "$backup"
cmp "$original/Contents/MacOS/photocraft-cli" "$target/Contents/MacOS/photocraft-cli"
diff -qr "$original" "$backup"
check_previous_backup
python3 - "$target/Contents/MacOS/PluginCraftLaunch" "$work" <<'PY'
import contextlib
import errno
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import time

launcher, work = map(Path, sys.argv[1:])
token_file = None
with contextlib.ExitStack() as stack:
    for old_port in (48281, 48282):
        listener = stack.enter_context(socket.socket())
        try:
            listener.bind(("127.0.0.1", old_port))
            listener.listen()
        except OSError as error:
            if error.errno != errno.EADDRINUSE:
                raise
    log = work / "launcher.log"
    temporary = work / "LauncherTemp"
    temporary.mkdir(mode=0o700)
    # Isolate the support folder and temporary folder as well as PhotoCraft's settings.
    environment = {**os.environ, "PHOTOCRAFT_CONFIG_DIR": str(work / "LauncherSettings"),
                   "PLUGINCRAFT_SUPPORT_DIR": str(work / "LauncherSupport"), "TMPDIR": str(temporary)}
    with log.open("w") as output:
        editor = subprocess.Popen([launcher, "--new-instance"], stdout=output, stderr=output, env=environment)
        try:
            deadline = time.monotonic() + 35
            while time.monotonic() < deadline and editor.poll() is None:
                lines = log.read_text(errors="replace").splitlines()
                token_prefix = "photocraft: control token file: "
                token_file = next((Path(line[len(token_prefix):]) for line in lines if line.startswith(token_prefix)), None)
                address_prefix = "photocraft: control server listening on 127.0.0.1:"
                address = next((line[len(address_prefix):] for line in lines if line.startswith(address_prefix)), None)
                if token_file is not None and address is not None:
                    break
                time.sleep(0.1)
            assert editor.poll() is None and token_file is not None and address is not None, log.read_text()
            exchange = token_file.parent.resolve()
            assert exchange.parent == temporary.resolve() and exchange.name.startswith("plugincraft-host."), exchange
            port_file = exchange / "control-port"
            port = int(port_file.read_text())
            assert port == int(address) and 0 < port < 65536 and port not in (48281, 48282), port
            assert all(not (stat.S_IMODE(path.stat().st_mode) & 0o077) for path in (exchange, port_file, token_file))
            with socket.create_connection(("127.0.0.1", port), timeout=3):
                pass
            assert exchange.is_dir() and editor.poll() is None
        finally:
            if editor.poll() is None:
                editor.terminate()
                try:
                    editor.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    editor.kill()
                    editor.wait()
        # The launcher removes its own exchange folder once the editor has exited.
        deadline = time.monotonic() + 10
        while exchange.exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        assert not exchange.exists(), "The launcher left its exchange folder after the editor quit."
        assert list(temporary.iterdir()) == [], list(temporary.iterdir())
print("PhotoCraft launched with a private dynamic control port while both former ports were occupied, and its exchange folder was removed after it quit.")
PY
"$source_root/Tests/PhotoCraftBridgeSmoke.sh" "$target/Contents/MacOS/PhotoCraft"

# A present malformed fingerprint must not be mistaken for an older installation.
cp "$target/Contents/Info.plist" "$work/patched-info.plist"
for bad_marker in integer string; do
    python3 - "$target/Contents/Info.plist" "$bad_marker" <<'PY'
from pathlib import Path
import plistlib
import sys
path = Path(sys.argv[1])
info = plistlib.loads(path.read_bytes())
info['PluginCraftOriginalExecutableSHA256'] = 123 if sys.argv[2] == 'integer' else '0' * 64
path.write_bytes(plistlib.dumps(info))
PY
    /usr/bin/codesign --force --sign - "$target"
    cp "$target/Contents/Info.plist" "$work/corrupt-info.plist"
    if "$work/PatcherTest" restore-any "$target" > "$work/error.log" 2>&1; then
        printf '%s\n' 'A corrupted original fingerprint was accepted.' >&2
        exit 1
    fi
    /usr/bin/grep -Fq 'fingerprint' "$work/error.log"
    cmp "$work/corrupt-info.plist" "$target/Contents/Info.plist"
    diff -qr "$original" "$backup"
done
cp "$work/patched-info.plist" "$target/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$target"

# Restore must work with no downloaded or bundled payload, even when this patcher
# was built for a different PhotoCraft release. A fresh install records the source
# fingerprint; legacy installations are verified through their signed backup.
"$work/PatcherTest" restore-any "$target"
diff -qr "$original" "$target"
test ! -e "$backup"
"$work/PatcherTest" apply "$target" "$resources"
/usr/libexec/PlistBuddy -c 'Delete :PluginCraftOriginalExecutableSHA256' "$target/Contents/Info.plist"
/usr/bin/codesign --force --sign - "$target"

rm "$backup_dir/.plugincraft-transaction"
PLUGINCRAFT_TEST_PAUSE=after-restore-swap \
    "$work/PatcherTest" restore-any "$target" > "$work/paused.log" 2>&1 &
paused=$!
wait_for_pause
test -d "$backup"
diff -qr "$original" "$target"
stop_paused

"$work/PatcherTest" restore-any "$target"
test ! -e "$backup"
diff -qr "$original" "$target"
/usr/bin/codesign --verify --deep --strict "$target"
check_previous_backup
printf '%s\n' 'The in-place patch blocked concurrent transactions and recovered interrupted Apply and Restore without losing the signed original.'
if [ "$backup_dir" != "$legacy_backup" ]; then
    printf '%s\n' 'Apply and Restore preserved the previous PhotoCraft backup beside an upgraded app.'
fi
