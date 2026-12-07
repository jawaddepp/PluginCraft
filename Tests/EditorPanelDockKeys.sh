#!/bin/zsh
# Own AppKit fixture for the dock's history shortcuts. Run from the repository root.
# The fixture editor view pairs a key-up only with a key-down it received itself, and its Edit menu,
# like PhotoCraft's, turns a ⌘Z key equivalent into a key press with no key-up. Through the menu a
# second ⌘Z is therefore a repeat; given to the editor's view, every history shortcut pairs.
# The keys are pressed one after another with the editor's view focused the whole time (no refocus
# between them clears a stuck key), also as a non-Latin layout reports them: with ⌘ held AppKit names
# the key by the layout's ⌘ table ("z"), while `charactersIgnoringModifiers` gives the layout's own
# letter (Arabic "ظ"), and as a Latin layout that moves Z (AZERTY) reports them.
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
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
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

    let web = WKWebView(frame: .zero)
    var notified = 0
    let dock = try EditorPanelDock(webView: web, title: "Fixture", panelPicker: nil, panelMenuButton: NSButton(),
                                   onHistoryShortcut: { notified += 1 },
                                   onFirstLayout: {}, onVisibilityChange: { _ in }, onClose: {})
    dock.attach(to: editor)

    func pump(_ seconds: TimeInterval = 0.02) {
        let end = Date().addingTimeInterval(seconds)
        while let event = app.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) {
            // Like the editor's window library, give the key window the key-ups AppKit drops while ⌘ is held.
            if event.type == .keyUp, event.modifierFlags.contains(.command) { window.sendEvent(event) } else { app.sendEvent(event) }
        }
    }
    func key(_ flags: NSEvent.ModifierFlags, repeating: Bool = false, letter: String? = nil, ignoring: String? = nil, code: UInt16 = 6) {
        let letter = letter ?? (flags.contains(.shift) ? "Z" : "z")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: letter,
                                         charactersIgnoringModifiers: ignoring ?? letter, isARepeat: repeating && type == .keyDown, keyCode: code)!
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

    // With the panel hidden, the dock leaves the editor's keys alone.
    window.makeFirstResponder(editor)
    try "bad\n".write(to: rect, atomically: true, encoding: .utf8)
    pump(0.3)
    let menuBefore = editor.menuPresses
    key(.command)
    check(editor.menuPresses == menuBefore + 1 && notified == 15, "the hidden dock still took ⌘Z")
    check(!dock.performHistoryShortcut(redo: false), "the hidden dock ran a history shortcut from its page")
    dock.detach()
    print("Dock history shortcuts reached the editor's view as paired key presses, repeated without refocus and with non-Latin and AZERTY layouts; the page's shortcuts reached it the same way; other ⌘ shortcuts, text entry and a hidden dock kept AppKit's routing.")
}

MainActor.assumeIsolated { do { try run() } catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) } }
SWIFT
xcrun swiftc -swift-version 6 "$source" "$work/main.swift" -o "$work/check"
"$work/check" "$work"
