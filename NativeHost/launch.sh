#!/bin/sh
set -eu

umask 077
macos=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# The in-place launcher shares this folder, so both apps find the same saved CCX and activations.
export PLUGINCRAFT_SUPPORT_DIR="${PLUGINCRAFT_SUPPORT_DIR:-$HOME/Library/Application Support/PluginCraft}"
support="$PLUGINCRAFT_SUPPORT_DIR/PhotoCraft Host"
if ! mkdir -p "$support/Settings"; then
  exec "$macos/PhotoCraft" "$@"
fi
export PHOTOCRAFT_CONFIG_DIR="$support/Settings"
if ! exchange=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-host.XXXXXXXX"); then
  exec "$macos/PhotoCraft" "$@"
fi
# Remove this launch's private exchange folder after the editor exits, including after a crash
# or a forced quit. `exec` keeps this process ID and start time, so a detached watcher polls that
# exact process. It removes only the folder this launch created: the same path, inode and owner.
# A second running instance has its own folder and watcher.
editor_pid=$$
editor_started=$(/bin/ps -o lstart= -p "$editor_pid" 2>/dev/null) || editor_started=
exchange_inode=$(/usr/bin/stat -f %i "$exchange" 2>/dev/null) || exchange_inode=
# Without a reliable identity, keep the folder rather than risk removing it early.
if [ -n "$editor_started" ] && [ -n "$exchange_inode" ]; then
  (
    trap '' HUP INT TERM
    while [ "$(/bin/ps -o lstart= -p "$editor_pid" 2>/dev/null)" = "$editor_started" ]; do
      /bin/sleep 2
    done
    if [ -d "$exchange" ] && [ ! -L "$exchange" ] && [ -O "$exchange" ] &&
       [ "$(/usr/bin/stat -f %i "$exchange" 2>/dev/null)" = "$exchange_inode" ]; then
      /bin/rm -rf -- "$exchange"
    fi
  ) </dev/null >/dev/null 2>&1 &
fi
export PLUGINCRAFT_HOST_PORT_FILE="$exchange/control-port"
export PLUGINCRAFT_HOST_TOKEN_FILE="$exchange/control.token"
export PLUGINCRAFT_HOST_EXCHANGE="$exchange"
export PLUGINCRAFT_HOST_COMMAND_FILE="$exchange/open-ccx"
export PLUGINCRAFT_HOST_DOCK_FILE="$exchange/dock-width"
export PLUGINCRAFT_HOST_DOCK_RECT_FILE="$exchange/dock-rect"
exec "$macos/PhotoCraft" --control 0 \
  --control-token-file "$PLUGINCRAFT_HOST_TOKEN_FILE" \
  --automation-read-root "$PLUGINCRAFT_HOST_EXCHANGE" \
  --automation-write-root "$PLUGINCRAFT_HOST_EXCHANGE" "$@"
