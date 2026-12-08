#!/bin/zsh
# Own AppKit fixture for the busy spinner's child window. Run from the repository root in a desktop
# session; it shows one small window of its own and moves no real pointer (the pointer, the window under
# it, the clock and app activity are injected). It checks that the spinner appears only after the delay,
# beside the injected pointer, as a child of the host window that takes no mouse events and never becomes
# key; that it follows the pointer and hides at once outside the window, over another window, while the
# app is inactive, while a sheet is open or a suspension is held, and when work ends; that a queued
# operation continues it without a new delay; that Reduce Motion stops the animation; that it announces
# once per period of work; and that stopping it, or closing the host, leaves no window behind.
set -euo pipefail
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-busy-window.XXXXXX")
trap 'rm -rf "$work"' EXIT
source=${DOCK_SOURCE:-Sources/EditorPanelDock.swift}
cat > "$work/main.swift" <<'SWIFT'
import AppKit

struct Failure: Error, CustomStringConvertible { let description: String }

@MainActor final class Fake {
    var clock: TimeInterval = 1_000
    var pointer = NSPoint.zero
    var windowAtPointer = 0
    var active = true
    var reduceMotion = false
    var announcements: [String] = []
}

@MainActor func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
}

@MainActor func spin(_ seconds: TimeInterval = 0.08) async {
    try? await Task.sleep(for: .seconds(seconds))
}

@MainActor func snapshot(_ window: NSWindow?) -> Data? {
    guard let view = window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep.tiffRepresentation
}

@MainActor func run() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let host = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 480, height: 320),
                        styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    host.title = "Own busy pointer fixture"
    host.isReleasedWhenClosed = false
    let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
    host.contentView?.addSubview(field)
    app.activate(ignoringOtherApps: true)
    host.makeKeyAndOrderFront(nil)
    host.makeFirstResponder(field)
    await spin(0.3)
    let fake = Fake()
    fake.windowAtPointer = host.windowNumber
    fake.pointer = NSPoint(x: host.frame.midX, y: host.frame.midY)
    var environment = PanelBusyPointer.Environment()
    environment.now = { fake.clock }
    environment.pointer = { fake.pointer }
    environment.windowNumberAtPointer = { _ in fake.windowAtPointer }
    environment.appActive = { fake.active }
    environment.reduceMotion = { fake.reduceMotion }
    environment.announce = { message, window in
        if window === host { fake.announcements.append(message) }
    }
    let pointer = PanelBusyPointer(host: host, announcement: "Own panel is processing", environment: environment)
    let responder = host.firstResponder

    pointer.setBusy(true)
    await spin()
    try check(!pointer.isShowing && host.childWindows?.isEmpty != false, "The spinner showed before the delay.")
    fake.clock += PanelBusyPointer.showDelay
    await spin()
    guard pointer.isShowing, let overlay = host.childWindows?.first else { throw Failure(description: "The spinner did not show after the delay.") }
    try check(overlay.ignoresMouseEvents && !overlay.canBecomeKey && !overlay.canBecomeMain && !overlay.isKeyWindow,
              "The spinner window can take the mouse or the keys.")
    try check(host.isKeyWindow && host.firstResponder === responder, "Showing the spinner moved the keys.")
    try check(overlay.frame == PanelBusyBadge.frame(pointer: fake.pointer), "The spinner is not beside the pointer.")
    try check(fake.announcements.isEmpty, "The spinner announced before the announcement delay.")

    let centerPointer = fake.pointer
    fake.pointer = NSPoint(x: host.frame.maxX - 1, y: host.frame.minY + 1)
    await spin()
    try check(host.frame.contains(overlay.frame) && !overlay.frame.contains(fake.pointer),
              "At an edge the spinner left its host or covered the hot spot.")
    fake.pointer = centerPointer
    fake.windowAtPointer = overlay.windowNumber
    await spin()
    try check(pointer.isShowing, "The pointer crossing its own overlay caused a hide.")
    fake.windowAtPointer = host.windowNumber

    fake.pointer.x += 37
    fake.pointer.y -= 11
    await spin()
    try check(overlay.frame == PanelBusyBadge.frame(pointer: fake.pointer), "The spinner did not follow the pointer.")
    let frameA = snapshot(overlay)
    fake.clock += 1.0 / 12
    await spin()
    try check(snapshot(overlay) != frameA, "The spinner did not animate.")
    fake.reduceMotion = true
    await spin()
    let still = snapshot(overlay)
    fake.clock += 1.0 / 12
    await spin()
    try check(snapshot(overlay) == still, "The spinner moved with Reduce Motion on.")
    fake.reduceMotion = false

    fake.clock += PanelBusyPointer.announcementDelay
    await spin()
    try check(fake.announcements == ["Own panel is processing"], "Long work did not announce once.")
    fake.clock += 5
    await spin()
    try check(fake.announcements.count == 1, "Long work announced again.")

    let inside = fake.pointer
    fake.pointer = NSPoint(x: host.frame.maxX + 40, y: host.frame.midY)
    await spin()
    try check(!pointer.isShowing && overlay.parent == nil, "The spinner stayed with the pointer outside the window.")
    fake.pointer = inside
    await spin()
    try check(pointer.isShowing && overlay.parent === host, "The spinner did not return inside the window.")
    fake.windowAtPointer = host.windowNumber + 1
    await spin()
    try check(!pointer.isShowing, "The spinner showed over another window.")
    fake.windowAtPointer = host.windowNumber
    fake.active = false
    await spin()
    try check(!pointer.isShowing, "The spinner showed while another app was active.")
    fake.active = true
    await spin()
    try check(pointer.isShowing, "The spinner did not return when the app became active.")

    let suspension = pointer.suspend()
    try check(!pointer.isShowing, "A suspension did not hide the spinner at once.")
    await spin()
    try check(!pointer.isShowing, "The spinner showed during a suspension.")
    suspension.end()
    try check(pointer.isShowing, "Ending the suspension did not show the spinner again.")

    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
    host.beginSheet(sheet, completionHandler: nil)
    await spin(0.4)
    try check(!pointer.isShowing, "The spinner showed while a sheet waited for the user.")
    host.endSheet(sheet)
    await spin(0.4)
    try check(pointer.isShowing, "The spinner did not return after the sheet.")

    pointer.setBusy(false)
    try check(!pointer.isShowing && host.childWindows?.isEmpty != false, "Finished work kept the spinner.")
    fake.clock += PanelBusyPointer.continuation / 2
    pointer.setBusy(true)
    try check(pointer.isShowing, "A queued operation right after the last one waited for a new delay.")
    try check(fake.announcements.count == 1, "A queued operation announced again.")
    pointer.setBusy(false)
    fake.clock += PanelBusyPointer.continuation * 2
    pointer.setBusy(true)
    await spin()
    try check(!pointer.isShowing, "Work after a pause skipped the delay.")
    fake.clock += PanelBusyPointer.showDelay
    await spin()
    try check(pointer.isShowing, "Work after a pause did not show.")

    pointer.stop()
    try check(!pointer.isShowing && host.childWindows?.isEmpty != false, "Stopping left the spinner window.")

    // Several sub-second operations form one period of work and still announce once.
    let beforeQueued = fake.announcements.count
    let queued = PanelBusyPointer(host: host, announcement: "Own queued work", environment: environment)
    for _ in 0..<3 {
        queued.setBusy(true)
        fake.clock += 0.4
        await spin()
        queued.setBusy(false)
        fake.clock += 0.1
    }
    try check(fake.announcements.count == beforeQueued + 1, "A burst of short work never announced, or announced repeatedly.")
    queued.stop()

    let beforeSheet = fake.announcements.count
    let blocked = PanelBusyPointer(host: host, announcement: "Own blocked work", environment: environment)
    host.beginSheet(sheet, completionHandler: nil)
    await spin(0.4)
    blocked.setBusy(true)
    fake.clock += PanelBusyPointer.announcementDelay + 1
    await spin()
    try check(fake.announcements.count == beforeSheet, "Processing was announced while a sheet waited for input.")
    host.endSheet(sheet)
    await spin(0.4)
    try check(fake.announcements.count == beforeSheet + 1, "Visible work did not announce after its sheet closed.")
    blocked.stop()
    pointer.setBusy(true)
    fake.clock += 5
    await spin()
    try check(!pointer.isShowing, "A stopped spinner showed again.")

    let second = PanelBusyPointer(host: host, announcement: "Own panel is processing", environment: environment)
    second.setBusy(true)
    fake.clock += PanelBusyPointer.showDelay
    await spin()
    try check(second.isShowing, "A second spinner did not show.")
    host.miniaturize(nil)
    // Let AppKit complete the real animation before advancing the injected clock.
    await spin(0.8)
    let beforeMinimized = fake.announcements.count
    fake.clock += PanelBusyPointer.announcementDelay + 1
    await spin()
    try check(!second.isShowing, "The spinner showed while the window was minimized.")
    try check(fake.announcements.count == beforeMinimized, "Processing was announced while the host was minimized.")
    host.deminiaturize(nil)
    await spin(0.8)
    host.close()
    await spin()
    try check(!second.isShowing, "The spinner outlived its window.")
    second.stop()
}

Task { @MainActor in
    do {
        try await run()
        print("Busy pointer child window, placement, hiding, suspension, sheet, motion and teardown passed.")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        exit(1)
    }
}
NSApplication.shared.run()
SWIFT
/usr/bin/xcrun swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos13.0" "$source" "$work/main.swift" -o "$work/busy-window"
[[ ${PANEL_BUSY_WINDOW_COMPILE_ONLY:-0} == 1 ]] && { print "Compiled the busy pointer window fixture."; exit 0; }
"$work/busy-window"
