#!/bin/sh
# Headless tests only: fake color presentations and operation-notice policy. No windows are opened.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-feedback.XXXXXXXX")
trap 'rm -rf "$work"' EXIT HUP INT TERM
target="$(uname -m)-apple-macos13.0"
/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -target "$target" \
  Sources/PanelColorPicker.swift Tests/PanelColorPickerLogic.swift -o "$work/colors"
"$work/colors"
/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -target "$target" \
  Sources/PanelColorPicker.swift Tests/PanelColorWheelDrawing.swift -o "$work/wheel"
"$work/wheel"
set --
for source in Sources/*.swift; do
  [ "$source" = Sources/App.swift ] || set -- "$@" "$source"
done
/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library -target "$target" \
  Shared/UXPWire.swift "$@" Tests/PanelRuntimeFailures.swift -o "$work/notices"
"$work/notices" --policy-only
./Tests/PanelBusyPointer.sh
