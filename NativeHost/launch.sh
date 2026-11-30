#!/bin/sh
set -eu

umask 077
macos=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
support="$HOME/Library/Application Support/PluginCraft/PhotoCraft Host"
mkdir -p "$support/Exchange" "$support/Settings"
export PHOTOCRAFT_CONFIG_DIR="$support/Settings"
export PLUGINCRAFT_HOST_PORT=48281
export PLUGINCRAFT_HOST_TOKEN_FILE="$support/control.token"
export PLUGINCRAFT_HOST_EXCHANGE="$support/Exchange"
export PLUGINCRAFT_HOST_COMMAND_FILE="$support/Exchange/open-ccx-$$"
exec "$macos/PhotoCraft" --control "$PLUGINCRAFT_HOST_PORT" \
  --control-token-file "$PLUGINCRAFT_HOST_TOKEN_FILE" \
  --automation-read-root "$PLUGINCRAFT_HOST_EXCHANGE" \
  --automation-write-root "$PLUGINCRAFT_HOST_EXCHANGE" "$@"
