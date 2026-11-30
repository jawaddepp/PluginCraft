#!/bin/sh
set -eu

umask 077
macos=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
support="$HOME/Library/Application Support/PluginCraft/PhotoCraft Host"
if ! mkdir -p "$support/Settings"; then
  exec "$macos/PhotoCraft" "$@"
fi
export PHOTOCRAFT_CONFIG_DIR="$support/Settings"
if ! exchange=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-host.XXXXXXXX"); then
  exec "$macos/PhotoCraft" "$@"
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
