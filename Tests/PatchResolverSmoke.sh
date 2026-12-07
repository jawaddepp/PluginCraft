#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-resolver-build.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 1' HUP INT TERM
/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
    NativeHost/PatchResolver.swift Tests/PatchResolverSmoke.swift -lz -o "$work/PatchResolverSmoke"
"$work/PatchResolverSmoke"
