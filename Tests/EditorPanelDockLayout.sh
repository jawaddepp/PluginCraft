#!/bin/zsh
# Own AppKit and WebKit checks for the dock's wide layout on laptop-sized editor windows. Run from the repository root.
# It compiles the production `Sources/EditorPanelDock.swift` (or `DOCK_SOURCE`) with `Tests/EditorPanelDockLayout.swift`
# and drives a real dock in an offscreen window that is never shown or activated, with a real WKWebView loading the
# original fixture `Tests/Fixtures/PanelWideLayout.html`, through `attach`, the dock's frame timer and its own buttons.
# A stand-in for the editor answers the dock's width requests with the editor's own allocation (the canvas keeps
# 40% of the window), so a laptop window gets a compact dock for a wide request. The wide layout button must still
# open the page's wide viewport, over part of the editor and inside its view, with the preview and controls
# reachable, and give the editor its dock and clicks back when the panel is collapsed, compact or closed.
# Pass a directory to keep PNG captures (the editor's reserved dock rectangle is outlined in dashed yellow).
set -euo pipefail
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-dock-layout.XXXXXX")
trap 'rm -rf "$work"' EXIT
source=${DOCK_SOURCE:-Sources/EditorPanelDock.swift}
cp Tests/EditorPanelDockLayout.swift "$work/main.swift"
xcrun swiftc -swift-version 6 -warnings-as-errors "$source" "$work/main.swift" -o "$work/check"
"$work/check" "$work" Tests/Fixtures/PanelWideLayout.html ${1:+"$1"}
