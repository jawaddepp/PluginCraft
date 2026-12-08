#!/bin/zsh
# Headless checks for the busy spinner shown next to the pointer while a panel operation runs. Run from
# the repository root. It compiles the production `Sources/EditorPanelDock.swift` with an own driver and
# opens no window: the owner-stamped run state (stale and out-of-order notices, native failure, a new
# page), the per-frame show decision (delay, suspension, inactive app, hidden or blocked window, pointer
# elsewhere), suspension tokens, the badge's place beside the hot spot, and the badge drawn offscreen in
# light and dark appearances (contrast, animation frames). `Tests/PanelBusyPointerWindow.sh` covers the
# child window itself and needs a desktop session.
set -euo pipefail
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-busy-pointer.XXXXXX")
trap 'rm -rf "$work"' EXIT
source=${DOCK_SOURCE:-Sources/EditorPanelDock.swift}
cat > "$work/main.swift" <<'SWIFT'
import AppKit

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
}

func verifyActivity() throws {
    var activity = PanelBusyActivity()
    try check(!activity.running, "A new page started busy.")
    activity.receive(phase: "succeeded", owner: 1)
    activity.receive(phase: "failed", owner: 1)
    try check(!activity.running, "An unowned end started work.")
    activity.receive(phase: "begin", owner: 1)
    try check(activity.running, "Begin did not start the spinner.")
    activity.receive(phase: "succeeded", owner: 1)
    try check(!activity.running, "Success did not stop the spinner.")

    activity.receive(phase: "begin", owner: 2)
    activity.receive(phase: "succeeded", owner: 1)
    activity.receive(phase: "failed", owner: 1)
    try check(activity.running, "A late end of an earlier operation cleared the current one.")
    activity.receive(phase: "begin", owner: 1)
    activity.receive(phase: "succeeded", owner: 1)
    try check(activity.running, "A stale begin took ownership from the current operation.")
    activity.receive(phase: "progress", owner: 2)
    try check(activity.running, "An unknown phase changed the state.")
    activity.receive(phase: "failed", owner: 2)
    try check(!activity.running, "Failure did not stop the spinner.")
    activity.receive(phase: "begin", owner: 2)
    try check(!activity.running, "An ended owner began again.")

    activity.receive(phase: "begin", owner: 3)
    activity.nativeFailure()
    try check(!activity.running, "A native failure did not stop the spinner before the SDK unwound.")
    activity.receive(phase: "failed", owner: 3)
    activity.receive(phase: "succeeded", owner: 3)
    try check(!activity.running, "The SDK's later notice restarted the spinner.")
    activity.receive(phase: "begin", owner: 4)
    try check(activity.running, "The next operation did not start after a native failure.")
    activity.receive(phase: "begin", owner: 0)
    activity.receive(phase: "begin", owner: -5)
    try check(activity.running, "An invalid owner changed the state.")

    activity.receive(phase: "cancelled", owner: 4)
    try check(!activity.running, "A cancelled operation left the spinner running.")

    activity.reset()
    try check(!activity.running, "A new page kept the old page's operation.")
    activity.receive(phase: "begin", owner: 1)
    try check(activity.running, "A new page could not start its first operation.")
}

func verifyConditions() throws {
    typealias Conditions = PanelBusyPointer.Conditions
    let delay = PanelBusyPointer.showDelay
    let ready = Conditions(busyFor: delay)
    try check(ready.showsSpinner, "Work past the delay did not show.")
    try check(!Conditions(busyFor: nil).showsSpinner, "Idle showed.")
    try check(!Conditions(busyFor: delay - 0.01).showsSpinner, "Short work flashed the spinner.")
    try check(!Conditions(busyFor: 0).showsSpinner, "Work showed before the delay.")
    var blocked = ready
    blocked.suspended = true
    try check(!blocked.showsSpinner, "A waiting picker or dialog showed the spinner.")
    blocked = ready
    blocked.appActive = false
    try check(!blocked.showsSpinner, "Another app's turn showed the spinner.")
    blocked = ready
    blocked.hostShown = false
    try check(!blocked.showsSpinner, "A hidden, minimized or covered window showed the spinner.")
    blocked = ready
    blocked.hostBlocked = true
    try check(!blocked.showsSpinner, "A sheet or modal window showed the spinner.")
    blocked = ready
    blocked.pointerOverHost = false
    try check(!blocked.showsSpinner, "The spinner showed with the pointer outside the window or over another one.")
}

@MainActor
func verifyPointerState() throws {
    final class Counter {
        var clock: TimeInterval = 100
        var announcements = 0
    }
    let state = Counter()
    var environment = PanelBusyPointer.Environment()
    environment.now = { state.clock }
    environment.pointer = { NSPoint(x: 10, y: 10) }
    environment.windowNumberAtPointer = { _ in 0 }
    environment.appActive = { true }
    environment.reduceMotion = { false }
    environment.announce = { _, _ in state.announcements += 1 }
    // No window: every decision stays off screen.
    let pointer = PanelBusyPointer(host: nil, announcement: "Own panel is processing", environment: environment)
    try check(!pointer.isBusy && !pointer.isShowing, "A new pointer was busy.")
    pointer.setBusy(true)
    try check(pointer.isBusy, "Busy was not kept.")
    state.clock += PanelBusyPointer.announcementDelay + 1
    let conditions = pointer.conditions(at: NSPoint(x: 10, y: 10))
    try check(conditions.busyFor == PanelBusyPointer.announcementDelay + 1, "The busy time did not follow the clock.")
    try check(!conditions.hostShown && !conditions.showsSpinner, "A pointer without a window would show.")
    pointer.setBusy(true)
    try check(pointer.conditions(at: .zero).busyFor == PanelBusyPointer.announcementDelay + 1,
              "A repeated busy report restarted the delay.")

    let first = pointer.suspend()
    let second = pointer.suspend()
    try check(pointer.isSuspended && pointer.conditions(at: .zero).suspended, "A suspension did not hold.")
    first.end()
    first.end()
    try check(pointer.isSuspended, "Ending one token twice released another holder.")
    second.end()
    try check(!pointer.isSuspended, "Ending every token did not resume.")
    pointer.setBusy(false)
    try check(!pointer.isBusy && pointer.conditions(at: .zero).busyFor == nil, "Idle kept the busy time.")

    // Continuation is about work, including work while the pointer is elsewhere. It must not
    // depend on whether the previous spinner happened to be visible at the moment it ended.
    state.clock += PanelBusyPointer.continuation / 2
    pointer.setBusy(true)
    try check((pointer.conditions(at: .zero).busyFor ?? 0) >= PanelBusyPointer.announcementDelay + 1,
              "Queued work lost its elapsed time when the badge was not visible.")
    pointer.setBusy(false)
    state.clock += PanelBusyPointer.continuation + 1
    pointer.setBusy(true)
    try check(pointer.conditions(at: .zero).busyFor == 0, "Independent work kept a previous period's delay.")
    pointer.setBusy(false)

    pointer.setBusy(true)
    let held = pointer.suspend()
    pointer.stop()
    try check(!pointer.isBusy && !pointer.isSuspended && !pointer.isShowing, "Stop left the pointer busy or suspended.")
    held.end()
    pointer.setBusy(true)
    state.clock += 5
    try check(!pointer.conditions(at: .zero).hostShown, "A stopped pointer kept its window.")
    pointer.stop()
    try check(state.announcements == 0, "A pointer without a window announced.")
}

func verifyGeometry() throws {
    let host = NSRect(x: -400, y: 100, width: 600, height: 400)
    for point in [NSPoint(x: -100, y: 300), NSPoint(x: 199, y: 101), NSPoint(x: -399, y: 101),
                  NSPoint(x: 199, y: 499), NSPoint(x: -399, y: 499)] {
        guard let frame = PanelBusyBadge.frame(pointer: point, within: host) else {
            throw Failure(description: "A badge that could fit was hidden at an edge.")
        }
        try check(host.contains(frame), "The badge escaped the host window at an edge.")
        try check(!frame.contains(point), "The flipped badge covered the pointer's tip.")
    }
    try check(PanelBusyBadge.frame(pointer: NSPoint(x: 5, y: 5), within: NSRect(x: 0, y: 0, width: 10, height: 10)) == nil,
              "A badge that cannot fit still draws outside the host.")
    for hotSpot in [NSPoint(x: 0, y: 0), NSPoint(x: 812.4, y: 300.6), NSPoint(x: -1440, y: 2000)] {
        let frame = PanelBusyBadge.frame(pointer: hotSpot)
        try check(frame.width == PanelBusyBadge.diameter && frame.height == PanelBusyBadge.diameter, "The badge has the wrong size.")
        try check(!frame.insetBy(dx: -1, dy: -1).contains(hotSpot), "The badge covers the hot spot.")
        try check(frame.minX > hotSpot.x + 8 && frame.maxY < hotSpot.y - 8, "The badge is not beside the pointer's tip.")
        try check(frame.minX == frame.minX.rounded() && frame.minY == frame.minY.rounded(), "The badge is not on whole points.")
    }
}

func render(_ appearanceName: NSAppearance.Name, phase: Int) throws -> NSBitmapImageRep {
    let pixels = 44
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                        bytesPerRow: 0, bitsPerPixel: 0),
          let appearance = NSAppearance(named: appearanceName) else { throw Failure(description: "No offscreen bitmap.") }
    // Two pixels per point, as on a Retina display.
    bitmap.size = NSSize(width: PanelBusyBadge.diameter, height: PanelBusyBadge.diameter)
    guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Failure(description: "No offscreen context.") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    appearance.performAsCurrentDrawingAppearance {
        PanelBusyBadge.draw(in: NSRect(x: 0, y: 0, width: PanelBusyBadge.diameter, height: PanelBusyBadge.diameter), phase: phase)
    }
    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return bitmap
}

/// The pixel composited over an opaque backdrop, as relative luminance (WCAG 2.2).
func luminance(_ bitmap: NSBitmapImageRep, x: Int, row: Int, over backdrop: CGFloat) -> CGFloat {
    var sample = [Int](repeating: 0, count: 4)
    bitmap.getPixel(&sample, atX: x, y: row)
    let alpha = CGFloat(sample[3]) / 255
    // Premultiplied components.
    let channels = (0..<3).map { min(1, CGFloat(sample[$0]) / 255 + backdrop * (1 - alpha)) }
    let linear = channels.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
    return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
}

func contrast(_ a: CGFloat, _ b: CGFloat) -> CGFloat { (max(a, b) + 0.05) / (min(a, b) + 0.05) }

func alpha(_ bitmap: NSBitmapImageRep, x: Int, row: Int) -> Int {
    var sample = [Int](repeating: 0, count: 4)
    bitmap.getPixel(&sample, atX: x, y: row)
    return sample[3]
}

func verifyDrawing() throws {
    for name in [NSAppearance.Name.aqua, .darkAqua] {
        let frame0 = try render(name, phase: 0)
        // 2 px per point, rows from the top: the leading spoke points up from the centre (22, 22).
        for backdrop in [0.0, 1.0] as [CGFloat] {
            let spoke = luminance(frame0, x: 22, row: 11, over: backdrop)
            let disc = luminance(frame0, x: 22, row: 4, over: backdrop)
            try check(contrast(spoke, disc) >= 3, "The leading spoke has under 3:1 contrast in \(name.rawValue) over \(backdrop).")
        }
        try check(alpha(frame0, x: 0, row: 0) == 0 && alpha(frame0, x: 43, row: 43) == 0, "The badge's corners are not clear.")
        try check(alpha(frame0, x: 22, row: 4) >= 230, "The disc is not nearly opaque behind the spokes.")
        let frame1 = try render(name, phase: 1)
        try check(frame0.tiffRepresentation != frame1.tiffRepresentation, "The spinner's frames do not differ.")
        let wrapped = try render(name, phase: PanelBusyBadge.spokes)
        try check(frame0.tiffRepresentation == wrapped.tiffRepresentation, "The spinner's cycle does not repeat.")
        let negative = try render(name, phase: -1)
        let last = try render(name, phase: PanelBusyBadge.spokes - 1)
        try check(negative.tiffRepresentation == last.tiffRepresentation, "A negative phase drew a different frame.")
    }
}

do {
    try verifyActivity()
    try verifyConditions()
    try MainActor.assumeIsolated { try verifyPointerState() }
    try verifyGeometry()
    try verifyDrawing()
    print("Busy pointer run state, show decisions, suspensions, placement and offscreen drawing passed headless.")
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
SWIFT
/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos13.0" "$source" "$work/main.swift" -o "$work/busy-pointer"
"$work/busy-pointer"
