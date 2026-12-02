#!/bin/sh
set -eu

# Checks both PhotoCraft launchers with a stand-in editor: each launch removes only its own
# private exchange folder after the editor exits, and both launchers use one support folder.
source_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-launcher.XXXXXXXX")
trap 'pkill -KILL -f "$work/" 2>/dev/null || :; rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM

python3 - "$source_root" "$work" <<'PY'
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import time

source_root, work = map(Path, sys.argv[1:])
home = work / "Home"
temporary = work / "tmp"
logs = work / "logs"
for folder in (home, temporary, logs):
    folder.mkdir(mode=0o700)
# Another session's exchange folder must survive every launch and exit below.
decoy = temporary / "plugincraft-host.OtherRun"
decoy.mkdir(mode=0o700)
(decoy / "control.token").write_text("other session")

editor = """#!/bin/sh
env > "$PLUGINCRAFT_TEST_LOGS/$$.env"
printf '%s\\n' "$@" > "$PLUGINCRAFT_TEST_LOGS/$$.args"
exec /bin/sleep 600
"""

def app(name, launcher, with_editor=True):
    macos = work / name / "Contents" / "MacOS"
    macos.mkdir(parents=True)
    (macos / "PluginCraftLaunch").write_bytes((source_root / "NativeHost" / launcher).read_bytes())
    (macos / "PluginCraftLaunch").chmod(0o755)
    if with_editor:
        (macos / "PhotoCraft").write_text(editor)
        (macos / "PhotoCraft").chmod(0o755)
    return macos / "PluginCraftLaunch"

in_place = app("PhotoCraft.app", "launch-in-place.sh")
separate = app("PhotoCraft with PluginCraft.app", "launch.sh")
broken = app("Broken.app", "launch-in-place.sh", with_editor=False)
environment = {key: value for key, value in os.environ.items()
               if not key.startswith(("PLUGINCRAFT_", "PHOTOCRAFT_"))}
environment.update(HOME=str(home), TMPDIR=str(temporary), PLUGINCRAFT_TEST_LOGS=str(logs))

def wait_for(check, label, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(0.05)
    raise AssertionError("Timed out waiting for " + label)

def launch(launcher):
    process = subprocess.Popen([launcher, "--new-instance"], env=environment,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    env_file = logs / f"{process.pid}.env"
    wait_for(lambda: env_file.exists() and env_file.stat().st_size > 0, "the stand-in editor")
    values = dict(line.split("=", 1) for line in env_file.read_text().splitlines() if "=" in line)
    exchange = Path(values["PLUGINCRAFT_HOST_EXCHANGE"])
    assert exchange.parent == temporary and exchange.name.startswith("plugincraft-host."), exchange
    assert exchange.is_dir() and stat.S_IMODE(exchange.stat().st_mode) == 0o700, exchange
    assert values["PLUGINCRAFT_HOST_TOKEN_FILE"] == str(exchange / "control.token")
    arguments = (logs / f"{process.pid}.args").read_text().splitlines()
    assert arguments[:2] == ["--control", "0"] and arguments[-1] == "--new-instance", arguments
    assert ["--automation-read-root", str(exchange)] == arguments[4:6], arguments
    return process, exchange, values

def gone(path, timeout=10):
    wait_for(lambda: not path.exists(), f"removal of {path.name}", timeout)

support = home / "Library" / "Application Support" / "PluginCraft"

# In-place launch: the folder stays while the editor runs and is removed after it quits.
editor_process, exchange, values = launch(in_place)
assert values["PLUGINCRAFT_SUPPORT_DIR"] == str(support), values
assert "PHOTOCRAFT_CONFIG_DIR" not in values, values
(exchange / "open-ccx").write_text("")
time.sleep(4.5)
assert exchange.is_dir() and editor_process.poll() is None, "The exchange folder was removed while the editor ran."
editor_process.terminate()
editor_process.wait(timeout=5)
gone(exchange)
print("In-place launch kept its exchange folder while the editor ran and removed it after the editor quit.")

# The separate app uses the same support folder, so both find one saved CCX library.
editor_process, exchange, values = launch(separate)
assert values["PLUGINCRAFT_SUPPORT_DIR"] == str(support), values
assert values["PHOTOCRAFT_CONFIG_DIR"] == str(support / "PhotoCraft Host" / "Settings"), values
editor_process.terminate()
editor_process.wait(timeout=5)
gone(exchange)
print("The separate app shares the in-place support folder and also removed its exchange folder.")

# Two running instances: a crash of one removes only its own folder.
first, first_exchange, _ = launch(in_place)
second, second_exchange, _ = launch(separate)
assert first_exchange != second_exchange
first.send_signal(signal.SIGKILL)
first.wait(timeout=5)
gone(first_exchange)
time.sleep(2.5)
assert second_exchange.is_dir() and second.poll() is None, "A second instance lost its exchange folder."
second.terminate()
second.wait(timeout=5)
gone(second_exchange)
print("A forced quit removed only that instance's folder while a second instance kept running.")

# A folder replaced at the same path is not the folder this launch created.
replaced_process, replaced, _ = launch(in_place)
moved = replaced.with_name(replaced.name + ".moved")
replaced.rename(moved)
replaced.mkdir(mode=0o700)
(replaced / "keep").write_text("different folder")
replaced_process.terminate()
replaced_process.wait(timeout=5)
time.sleep(4.5)
assert (replaced / "keep").read_text() == "different folder" and moved.is_dir()

# The editor fails to start: the launch's own folder is still removed.
before = set(temporary.iterdir())
failed = subprocess.run([broken], env=environment, capture_output=True, timeout=10)
assert failed.returncode != 0
wait_for(lambda: set(temporary.iterdir()) == before, "removal after a failed start")
assert (decoy / "control.token").read_text() == "other session"
print("Cleanup skipped a replaced folder, handled a failed start, and never touched another session's folder.")
PY
