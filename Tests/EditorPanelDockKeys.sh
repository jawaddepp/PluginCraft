#!/bin/zsh
# Own AppKit fixture for the editor window's history shortcuts once a dock was attached to it. Run from the repository root.
# The fixture editor view pairs a key-up only with a key-down it received itself, and its Edit menu,
# like PhotoCraft's, turns a ⌘Z key equivalent into a key press with no key-up. Through the menu a
# second ⌘Z is therefore a repeat; given to the editor's view, every history shortcut pairs.
# The keys are pressed one after another with the editor's view focused the whole time (no refocus
# between them clears a stuck key), also as a non-Latin layout reports them: with ⌘ held AppKit names
# the key by the layout's ⌘ table ("z"), while `charactersIgnoringModifiers` gives the layout's own
# letter (Arabic "ظ"), and as a Latin layout that moves Z (AZERTY) reports them.
# The window keeps this routing after its panel is hidden, closed and reopened (the usual Undo after
# Apply and close), until the window closes; a window that never had a panel keeps the menu's routing.
# A left click the editor takes outside the dock (a row of its own History panel can move the history
# without a menu action) tells the host to check the history, while the panel is shown or hidden; a click
# in the dock's page or controls, in another window, or after the panel closed does not.
set -euo pipefail
work=$(mktemp -d "${TMPDIR:-/tmp}/plugincraft-dock-keys.XXXXXX")
trap 'rm -rf "$work"' EXIT
source=${DOCK_SOURCE:-Sources/EditorPanelDock.swift}
cat > "$work/main.swift" <<'SWIFT'
import AppKit
import WebKit

@MainActor final class EditorView: NSView {
    var down: Set<UInt16> = []
    var fresh: [String] = []
    var menuPresses = 0
    var repeats = 0
    var presses = 0
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        presses += 1
        if event.isARepeat { repeats += 1 }
        if !event.isARepeat && !down.contains(event.keyCode) { fresh.append(event.charactersIgnoringModifiers ?? "") }
        down.insert(event.keyCode)
    }
    override func keyUp(with event: NSEvent) { down.remove(event.keyCode) }
    var modifiers: NSEvent.ModifierFlags = []
    override func flagsChanged(with event: NSEvent) { modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask) }
    /// The menu's key equivalent: a press the view never sees, so its key-up arrives unpaired.
    func menuKeyEquivalent(_ event: NSEvent) {
        menuPresses += 1
        if !down.contains(event.keyCode) { fresh.append(event.charactersIgnoringModifiers ?? "") }
        stuck.insert(event.keyCode)
    }
    var stuck: Set<UInt16> = []
}

@MainActor final class MenuTarget: NSObject {
    let editor: EditorView
    init(_ editor: EditorView) { self.editor = editor }
    @objc func history(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .keyDown { editor.menuKeyEquivalent(event) }
    }
    var custom = 0
    var closes = 0
    /// ⌘W, which a Latin layout with Z elsewhere (AZERTY) types on the key where QWERTY has Z.
    @objc func close(_ sender: Any?) { closes += 1 }
    /// A user's own binding, outside the history keys: ⌘Y for Redo.
    @objc func customRedo(_ sender: Any?) { custom += 1 }
}

/// The editor's main menu matches a key equivalent by the key's ⌘ letter, as AppKit does for a real key
/// press under a layout with its own ⌘ table (PhotoCraft's Edit menu took Arabic ⌘Z as Undo). A posted
/// event carries that letter in `characters`; AppKit's own matching of posted events reads only
/// `charactersIgnoringModifiers`, so it comes second.
final class CommandTableMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if held.contains(.command), let name = event.characters?.lowercased() {
            for item in items {
                guard let submenu = item.submenu,
                      let index = submenu.items.firstIndex(where: { $0.keyEquivalent == name && $0.keyEquivalentModifierMask == held })
                else { continue }
                submenu.performActionForItem(at: index)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@MainActor func check(_ condition: Bool, _ message: String) {
    if !condition { FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8)); exit(1) }
}

@MainActor func run() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let work = URL(fileURLWithPath: CommandLine.arguments[1])
    let rect = work.appendingPathComponent("dock-rect")
    setenv("PLUGINCRAFT_HOST_DOCK_FILE", work.appendingPathComponent("dock-width").path, 1)
    setenv("PLUGINCRAFT_HOST_DOCK_RECT_FILE", rect.path, 1)
    try "600 0 400 600 1000 600\n".write(to: rect, atomically: true, encoding: .utf8)

    let editor = EditorView(frame: CGRect(x: 0, y: 0, width: 1000, height: 600))
    let window = KeyWindow(contentRect: editor.frame, styleMask: .titled, backing: .buffered, defer: false)
    window.contentView = editor
    let field = NSTextField(frame: CGRect(x: 10, y: 10, width: 200, height: 24))
    editor.addSubview(field)
    let target = MenuTarget(editor)
    let menu = CommandTableMenu(), edit = NSMenu(title: "Edit"), editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
    for (title, mask) in [("Undo", NSEvent.ModifierFlags.command), ("Redo", [.command, .shift]), ("Toggle Last State", [.command, .option])] {
        let item = NSMenuItem(title: title, action: #selector(MenuTarget.history(_:)), keyEquivalent: "z")
        item.keyEquivalentModifierMask = mask
        item.target = target
        edit.addItem(item)
    }
    let customItem = NSMenuItem(title: "Redo (custom)", action: #selector(MenuTarget.customRedo(_:)), keyEquivalent: "y")
    customItem.target = target
    edit.addItem(customItem)
    let closeItem = NSMenuItem(title: "Close", action: #selector(MenuTarget.close(_:)), keyEquivalent: "w")
    closeItem.target = target
    edit.addItem(closeItem)
    editItem.submenu = edit
    menu.addItem(editItem)
    app.mainMenu = menu

    func makeDock(_ web: WKWebView = WKWebView(frame: .zero), clicked: (() -> Void)? = nil,
                  notify: @escaping () -> Void) throws -> EditorPanelDock {
        try EditorPanelDock(webView: web, title: "Fixture", panelPicker: nil, panelMenuButton: NSButton(),
                            onHistoryShortcut: notify, onEditorClick: clicked, onFirstLayout: {}, onVisibilityChange: { _ in }, onClose: {})
    }
    let web = WKWebView(frame: .zero)
    var notified = 0
    var clicks = 0
    let dock = try makeDock(web, clicked: { clicks += 1 }) { notified += 1 }
    dock.attach(to: editor)

    func pump(_ seconds: TimeInterval = 0.02) {
        let end = Date().addingTimeInterval(seconds)
        while let event = app.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            // Like the editor's window library, give the key window the key-ups AppKit drops while ⌘ is held.
            if event.type == .keyUp, event.modifierFlags.contains(.command) { (event.window ?? window).sendEvent(event) } else { app.sendEvent(event) }
        }
    }
    func key(_ flags: NSEvent.ModifierFlags, repeating: Bool = false, letter: String? = nil, ignoring: String? = nil, code: UInt16 = 6,
             in target: NSWindow? = nil) {
        let letter = letter ?? (flags.contains(.shift) ? "Z" : "z")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: (target ?? window).windowNumber, context: nil, characters: letter,
                                         charactersIgnoringModifiers: ignoring ?? letter, isARepeat: repeating && type == .keyDown, keyCode: code)!
            app.postEvent(event, atStart: false)
            pump()
        }
    }
    /// A left click at `point` (window coordinates): its press, then its release.
    func click(_ point: CGPoint, in target: NSWindow? = nil) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: (target ?? window).windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                           pressure: type == .leftMouseDown ? 1 : 0)!
            app.postEvent(event, atStart: false)
            pump()
        }
    }
    pump(0.2)

    // The editor's own view has the keys: every history shortcut is a fresh, paired press in that view.
    window.makeFirstResponder(editor)
    key(.command); key(.command); key([.command, .shift]); key([.command, .option])
    check(editor.menuPresses == 0, "the menu took \(editor.menuPresses) history shortcut(s) as unpaired key presses")
    check(editor.fresh == ["z", "z", "Z", "z"], "the editor read \(editor.fresh) instead of four separate history shortcuts")
    check(editor.down.isEmpty && editor.stuck.isEmpty, "a history key stayed down in the editor")
    check(notified == 4, "the host heard of \(notified) history shortcuts instead of 4")
    key(.command, repeating: true)
    check(editor.repeats == 1 && editor.menuPresses == 0, "a held ⌘Z's repeat did not reach the editor's view as a repeat")
    check(editor.fresh.count == 4 && notified == 4, "a key repeat counted as a new history shortcut")

    // Other shortcuts keep the menu's routing: a user's ⌘Y binding still runs from the menu.
    key(.command, letter: "y", code: 16)
    check(target.custom == 1 && editor.fresh.count == 4 && notified == 4, "the dock changed the routing of a custom ⌘Y binding")

    // A non-Latin layout (Arabic): the Z key's own letter is "ظ" ("'" with Shift), its ⌘ letter is z.
    // Repeated history shortcuts without any refocus between them each reach the editor's view as a
    // fresh, paired press, and none goes to the menu.
    let arabicStart = editor.fresh.count
    key(.command, ignoring: "ظ"); key(.command, ignoring: "ظ"); key(.command, ignoring: "ظ")
    key([.command, .shift], ignoring: "'"); key([.command, .shift], ignoring: "'")
    key([.command, .option], letter: "ظ", ignoring: "ظ")
    check(editor.menuPresses == 0, "with a non-Latin layout the menu took \(editor.menuPresses) history shortcut(s) as unpaired key presses")
    check(Array(editor.fresh.dropFirst(arabicStart)) == ["ظ", "ظ", "ظ", "'", "'", "ظ"],
          "with a non-Latin layout the editor read \(Array(editor.fresh.dropFirst(arabicStart))) instead of six separate history shortcuts")
    check(editor.down.isEmpty && editor.stuck.isEmpty, "with a non-Latin layout a history key stayed down in the editor")
    check(notified == 10, "with a non-Latin layout the host heard of \(notified - 4) history shortcuts instead of 6")
    // The layout's other ⌘ shortcuts keep the menu: ⌘Y types "غ" without ⌘.
    key(.command, letter: "y", ignoring: "غ", code: 16)
    check(target.custom == 2 && editor.fresh.count == arabicStart + 6 && notified == 10,
          "with a non-Latin layout the dock changed the routing of a custom ⌘Y binding")

    // A Latin layout with Z elsewhere (AZERTY): the key where QWERTY has Z types W, and ⌘ on it is the
    // menu's Close; the key that types Z is a history shortcut.
    key(.command, letter: "w")
    check(target.closes == 1 && editor.fresh.count == arabicStart + 6 && notified == 10, "the dock took ⌘W on the key where QWERTY has Z")
    key(.command, code: 13); key(.command, code: 13)
    check(editor.menuPresses == 0 && editor.fresh.count == arabicStart + 8 && editor.down.isEmpty && notified == 12,
          "⌘Z on the key that types Z on an AZERTY layout did not reach the editor's view as two paired presses")

    // Text entry keeps its own Undo: with the panel's page or an AppKit text field focused, ⌘Z keeps AppKit's
    // dispatch (here it reaches the menu, as before) instead of going to the editor's view.
    for responder in [web as NSView, field] {
        window.makeFirstResponder(responder)
        check(window.firstResponder === responder || field.currentEditor() != nil, "the fixture could not focus \(type(of: responder))")
        let menuBefore = editor.menuPresses, repeatsBefore = editor.repeats
        key(.command)
        check(editor.menuPresses == menuBefore + 1 && editor.repeats == repeatsBefore && notified == 12,
              "the dock changed ⌘Z for a focused \(type(of: responder))")
    }

    // A shortcut the panel's page passes on reaches the editor's view as its own press and release, and the
    // view is left with the modifiers held now, not the shortcut's.
    window.makeFirstResponder(web)
    let pressed = editor.fresh.count
    check(dock.performHistoryShortcut(redo: false) && dock.performHistoryShortcut(redo: false) && dock.performHistoryShortcut(redo: true),
          "the shown dock refused a history shortcut from its page")
    check(Array(editor.fresh.dropFirst(pressed)) == ["z", "z", "Z"], "the editor read \(editor.fresh.dropFirst(pressed)) from the page's shortcuts")
    check(editor.down.isEmpty, "a history key from the page stayed down in the editor")
    check(editor.modifiers == NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask), "the editor kept the shortcut's modifiers")
    check(notified == 15, "the host heard of \(notified) history shortcuts instead of 15")

    // Clicks in the editor outside the dock (its History panel draws its rows itself, and choosing one sends
    // no menu action) each tell the host once they end; clicks on the dock's header and page do not.
    check(dock.frame.minX == 600 && !dock.isHidden, "the fixture dock is not shown at x 600: \(dock.frame)")
    click(CGPoint(x: 100, y: 300)); click(CGPoint(x: 590, y: 590))
    check(clicks == 2 && notified == 15, "two editor clicks outside the dock told the host \(clicks) times")
    click(CGPoint(x: 700, y: 590)); click(CGPoint(x: 800, y: 300))
    check(clicks == 2, "clicks on the dock's header and page told the host as editor clicks")

    // Apply is clicked in the panel's page, then the panel is hidden: the page gives the keys back to the
    // editor's view, which keeps taking the history shortcuts as paired presses, and since no menu
    // notification follows them the host still hears of each. The page can't send one.
    window.makeFirstResponder(web)
    try "bad\n".write(to: rect, atomically: true, encoding: .utf8)
    pump(0.3)
    check(window.firstResponder === editor, "hiding the panel left the keys with \(String(describing: window.firstResponder))")
    let menuBefore = editor.menuPresses, hiddenStart = editor.fresh.count
    key(.command); key(.command); key([.command, .shift]); key([.command, .shift])
    check(editor.menuPresses == menuBefore && Array(editor.fresh.dropFirst(hiddenStart)) == ["z", "z", "Z", "Z"] && editor.down.isEmpty,
          "with the panel hidden the editor read \(Array(editor.fresh.dropFirst(hiddenStart))) and the menu took \(editor.menuPresses - menuBefore)")
    check(notified == 19, "with the panel hidden the host heard of \(notified - 15) history shortcuts instead of 4")
    check(!dock.performHistoryShortcut(redo: false), "the hidden dock ran a history shortcut from its page")
    // Hidden, the dock takes no click: where it was shown, the click is the editor's.
    click(CGPoint(x: 800, y: 300))
    check(clicks == 3, "with the panel hidden an editor click where the dock was shown told the host \(clicks - 2) times instead of once")

    // Apply is clicked in the shown panel's page, then the panel is closed, which detaches its dock and gives
    // the keys back to the editor's view. Undo and Redo, pressed again and again without refocus, each reach
    // the editor's view once and the menu takes none; nothing calls the closed panel's host. Other shortcuts
    // and a focused text field keep AppKit's routing.
    try "600 0 400 600 1000 600\n".write(to: rect, atomically: true, encoding: .utf8)
    pump(0.3)
    window.makeFirstResponder(web)
    check(window.firstResponder === web && notified == 19, "the fixture could not focus the shown panel's page")
    dock.detach()
    check(window.firstResponder === editor, "closing the panel left the keys with \(String(describing: window.firstResponder))")
    let closedStart = editor.fresh.count, closedPresses = editor.presses
    key(.command); key(.command); key([.command, .shift]); key([.command, .shift])
    key(.command, ignoring: "ظ"); key([.command, .shift], ignoring: "'")
    check(editor.menuPresses == menuBefore && Array(editor.fresh.dropFirst(closedStart)) == ["z", "z", "Z", "Z", "ظ", "'"]
          && editor.presses == closedPresses + 6 && editor.down.isEmpty,
          "after the panel closed the editor read \(Array(editor.fresh.dropFirst(closedStart))) and the menu took \(editor.menuPresses - menuBefore)")
    check(notified == 19 && !dock.performHistoryShortcut(redo: false), "the closed panel's host heard of a history shortcut")
    click(CGPoint(x: 100, y: 300))
    check(clicks == 3, "the closed panel's host heard of an editor click")
    key(.command, letter: "y", code: 16)
    check(target.custom == 3 && editor.presses == closedPresses + 6, "after the panel closed the routing of a custom ⌘Y binding changed")
    window.makeFirstResponder(field)
    key(.command)
    check(editor.menuPresses == menuBefore + 1 && editor.presses == closedPresses + 6, "after the panel closed ⌘Z left a focused text field")

    // Reopening a panel in the window adds no second route: each shortcut reaches the editor's view once and
    // only the open panel's host hears of it.
    try "600 0 400 600 1000 600\n".write(to: rect, atomically: true, encoding: .utf8)
    var reopenedNotified = 0
    let reopened = try makeDock { reopenedNotified += 1 }
    reopened.attach(to: editor)
    pump(0.2)
    window.makeFirstResponder(editor)
    let reopenedPresses = editor.presses
    key(.command); key([.command, .shift])
    check(editor.presses == reopenedPresses + 2 && editor.down.isEmpty && reopenedNotified == 2 && notified == 19,
          "after reopening, the editor took \(editor.presses - reopenedPresses) presses and the hosts heard \(reopenedNotified), \(notified - 19)")
    // Apply is clicked in the reopened panel's page, then the panel is collapsed to its rail: the keys go
    // back to the editor's view and the history shortcuts keep reaching it.
    window.makeFirstResponder(reopened.subviews.first { $0 is WKWebView })
    let collapse = reopened.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Collapse PluginCraft panel" }
    check(collapse != nil && window.firstResponder is WKWebView, "the fixture could not focus the reopened page or find its collapse button")
    let collapseMenu = editor.menuPresses
    collapse?.performClick(nil)
    reopened.layoutSubtreeIfNeeded()
    check(window.firstResponder === editor, "collapsing the panel left the keys with \(String(describing: window.firstResponder))")
    key(.command); key([.command, .shift])
    check(editor.presses == reopenedPresses + 4 && editor.down.isEmpty && reopenedNotified == 4 && editor.menuPresses == collapseMenu,
          "after collapsing, the editor took \(editor.presses - reopenedPresses - 2) presses and the menu \(editor.menuPresses - collapseMenu)")

    // A sheet on the window keeps AppKit's routing for the window's ⌘Z; once it ends, the route is back.
    let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: .titled, backing: .buffered, defer: false)
    window.beginSheet(sheet)
    pump(0.2)
    check(window.attachedSheet === sheet, "the fixture could not attach a sheet")
    let sheetMenu = editor.menuPresses
    key(.command)
    check(editor.menuPresses == sheetMenu + 1 && editor.presses == reopenedPresses + 4 && reopenedNotified == 4,
          "with a sheet on the window the route took ⌘Z")
    window.endSheet(sheet)
    pump(0.2)
    window.makeFirstResponder(editor)
    key(.command)
    check(editor.presses == reopenedPresses + 5 && editor.menuPresses == sheetMenu + 1 && reopenedNotified == 5,
          "after the sheet ended ⌘Z did not reach the editor's view")
    reopened.detach()
    key(.command)
    check(editor.presses == reopenedPresses + 6 && reopenedNotified == 5, "the second closed panel changed the window's ⌘Z")

    // Another editor window: never docked, it keeps the menu's routing; docked, its keys reach its own view and
    // its own panel's host only. Closed, it leaves the routing, which keeps neither the window nor its view.
    weak var closedWindow: NSWindow?
    weak var closedEditor: NSView?
    try autoreleasepool {
        let editor2 = EditorView(frame: editor.frame)
        let window2 = KeyWindow(contentRect: editor2.frame, styleMask: .titled, backing: .buffered, defer: false)
        window2.isReleasedWhenClosed = false
        window2.contentView = editor2
        window2.makeFirstResponder(editor2)
        let menuBefore = editor.menuPresses, presses = editor.presses
        key(.command, in: window2)
        check(editor.menuPresses == menuBefore + 1 && editor2.presses == 0, "a window that never had a panel lost the menu's ⌘Z")
        var notified2 = 0
        let dock2 = try makeDock { notified2 += 1 }
        dock2.attach(to: editor2)
        pump(0.2)
        key(.command, in: window2); key(.command, in: window2); key([.command, .shift], in: window2)
        check(editor2.fresh == ["z", "z", "Z"] && editor2.presses == 3 && editor2.down.isEmpty && notified2 == 3,
              "the second window's editor read \(editor2.fresh) and its host heard \(notified2)")
        check(editor.presses == presses && editor.menuPresses == menuBefore + 1 && reopenedNotified == 5,
              "the second window's history shortcuts reached the first window")
        key(.command)
        check(editor.presses == presses + 1 && editor2.presses == 3 && notified2 == 3, "the first window's ⌘Z reached the second window")
        var clicks2 = 0
        let clickDock = try makeDock(clicked: { clicks2 += 1 }) {}
        clickDock.attach(to: editor)
        pump(0.2)
        click(CGPoint(x: 100, y: 300), in: window2)
        check(clicks2 == 0, "a click in another window told the first window's host")
        click(CGPoint(x: 100, y: 300))
        check(clicks2 == 1, "a click in the first window's editor did not tell its host")
        clickDock.detach()
        dock2.detach()
        window2.close()
        closedWindow = window2
        closedEditor = editor2
    }
    pump(0.2)
    check(closedWindow == nil && closedEditor == nil, "a closed editor window or its view stayed alive")
    print("History shortcuts reached the editor's view as paired key presses, repeated without refocus and with non-Latin and AZERTY layouts, also with the panel hidden, closed and reopened; the page's shortcuts reached it the same way; other ⌘ shortcuts, text entry and windows without a panel kept AppKit's routing; editor clicks outside the dock told its host, other clicks did not.")
}

MainActor.assumeIsolated { do { try run() } catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) } }
SWIFT
xcrun swiftc -swift-version 6 -warnings-as-errors "$source" "$work/main.swift" -o "$work/check"
"$work/check" "$work"
