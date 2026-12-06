#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ ! -x "$1" ]; then
    printf '%s\n' "Usage: $0 '/path/to/PhotoCraft.app/Contents/MacOS/PhotoCraft' [log-directory]" >&2
    exit 2
fi
case "$1" in
    /*) editor=$1 ;;
    *) editor=$PWD/$1 ;;
esac
if [ "$#" -eq 2 ]; then
    case "$2" in
        /*) logs=$2 ;;
        *) logs=$PWD/$2 ;;
    esac
fi
cd "$(dirname "$0")/.."
if [ "$#" -eq 2 ]; then
    exec python3 Tests/SocialExportSmoke.py "$editor" "$logs"
fi
exec python3 Tests/SocialExportSmoke.py "$editor"
