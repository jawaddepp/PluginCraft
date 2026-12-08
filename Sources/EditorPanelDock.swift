import AppKit
import WebKit

@MainActor
final class EditorPanelDock: NSVisualEffectView {
    private static let collapsedWidth: CGFloat = 48
    private static let minimumPanelWidth: CGFloat = 180
    private static let minimumWideWidth: CGFloat = 744
    private let requestedWidth: URL
    private let allocatedRect: URL
    private let webView: WKWebView
    private let onClose: () -> Void
    private let onVisibilityChange: (Bool) -> Void
    private let onHistoryShortcut: (() -> Void)?
    private let onEditorClick: (() -> Void)?
    private let panelPicker: NSPopUpButton?
    private let panelMenuButton: NSButton
    private let heading: NSTextField
    private let widthButton = NSButton()
    private let toggle = NSButton()
    private let close = NSButton()
    private let divider = DockDivider()
    private var frameTimer: Timer?
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var compactWidth: CGFloat = 360
    private var wideWidth: CGFloat = 960
    private var dragWidth: CGFloat = 360
    private var collapsed = false
    private var usesWideLayout = false
    private var panelLimit: CGFloat = 1200
    private var onFirstLayout: (() -> Void)?
    private var panelVisible = false
    private var panelMenuAvailable = false
    private var minimumContentWidth: CGFloat?

    private var expandedWidth: CGFloat { usesWideLayout ? wideWidth : compactWidth }
    private var wideLayoutFits: Bool { panelLimit >= Self.minimumWideWidth }
    private var widthButtonLabel: String { usesWideLayout ? "Use compact panel layout" : "Use wide panel layout" }

    init(webView: WKWebView, title: String, panelPicker: NSPopUpButton?, panelMenuButton: NSButton,
         sourceContext: (label: String, help: String)? = nil, onHistoryShortcut: (() -> Void)? = nil,
         onEditorClick: (() -> Void)? = nil, onFirstLayout: @escaping () -> Void,
         onVisibilityChange: @escaping (Bool) -> Void, onClose: @escaping () -> Void) throws {
        let env = ProcessInfo.processInfo.environment
        guard let width = env["PLUGINCRAFT_HOST_DOCK_FILE"], let rect = env["PLUGINCRAFT_HOST_DOCK_RECT_FILE"] else {
            throw DockError("Open the updated PhotoCraft with PluginCraft app to use its dock.")
        }
        requestedWidth = URL(fileURLWithPath: width)
        allocatedRect = URL(fileURLWithPath: rect)
        self.webView = webView
        self.panelPicker = panelPicker
        self.panelMenuButton = panelMenuButton
        self.onClose = onClose
        self.onFirstLayout = onFirstLayout
        self.onVisibilityChange = onVisibilityChange
        self.onHistoryShortcut = onHistoryShortcut
        self.onEditorClick = onEditorClick
        heading = NSTextField(labelWithString: sourceContext.map { "\(title) — \($0.label)" } ?? title)
        super.init(frame: .zero)
        material = .sidebar
        blendingMode = .withinWindow
        setAccessibilityLabel("PluginCraft panel")
        heading.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        heading.lineBreakMode = .byTruncatingTail
        heading.toolTip = sourceContext?.help
        heading.setAccessibilityHelp(sourceContext?.help)
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        close.target = self
        close.action = #selector(closeDock)
        close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        close.toolTip = "Close PluginCraft panel"
        close.setAccessibilityLabel("Close PluginCraft panel")
        toggle.target = self
        toggle.action = #selector(toggleCollapsed)
        configureToggle()
        widthButton.target = self
        widthButton.action = #selector(toggleWideLayout)
        configureWidthButton()
        for button in [widthButton, toggle, close] {
            button.bezelStyle = .recessed
            button.controlSize = .small
        }
        divider.dragStarted = { [weak self] in
            guard let self else { return }
            self.dragWidth = self.bounds.width
        }
        divider.dragged = { [weak self] delta in
            guard let self else { return }
            self.resize(to: self.dragWidth + delta)
        }
        divider.stepped = { [weak self] delta in
            guard let self else { return }
            self.resize(to: self.bounds.width + delta)
        }
        webView.translatesAutoresizingMaskIntoConstraints = false
        for view in [webView, heading, panelMenuButton, widthButton, toggle, close, divider] { addSubview(view) }
        if let panelPicker { addSubview(panelPicker) }
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor, constant: 34),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        try request(width: expandedWidth)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func attach(to content: NSView) {
        isHidden = true
        content.addSubview(self, positioned: .above, relativeTo: nil)
        if let window = content.window { EditorHistoryKeys.shared.route(window, editorView: content, listener: self) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handlePasteShortcut(event)
        }
        if onEditorClick != nil {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                self?.editorClicked(event)
                return event
            }
        }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshFrame() }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
        refreshFrame()
    }

    func detach() {
        EditorHistoryKeys.shared.resign(self)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        frameTimer?.invalidate()
        frameTimer = nil
        returnKeysToEditor()
        removeFromSuperview()
        try? FileManager.default.removeItem(at: requestedWidth)
    }

    private func handlePasteShortcut(_ event: NSEvent) -> NSEvent? {
        guard panelVisible, !webView.isHidden, let window, window.isKeyWindow,
              (event.window ?? NSApp.keyWindow) === window,
              let responder = window.firstResponder as? NSView,
              responder === webView || responder.isDescendant(of: webView),
              event.charactersIgnoringModifiers?.lowercased() == "v" else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers == .command || modifiers == .control else { return event }
        // Give the focused panel AppKit's ordinary Paste action before the editor's Edit menu.
        return NSApp.sendAction(#selector(NSText.paste(_:)), to: webView, from: nil) ? nil : event
    }

    /// The panel's page or a dock control is about to leave sight with the keys (the usual case: Apply was
    /// clicked in the page, then the panel is closed or collapsed). AppKit would leave the window itself
    /// with the keys, so the editor's view would get no key until a click on the canvas; give the keys back
    /// to the editor's view, as that click would. Collapsing keeps a focused dock button focused.
    private func returnKeysToEditor(from leaving: [NSView]? = nil) {
        guard let window, let editorView = superview, let responder = window.firstResponder as? NSView,
              (leaving ?? [self]).contains(where: { responder.isDescendant(of: $0) }) else { return }
        window.makeFirstResponder(editorView)
    }

    /// A click the editor takes can move its history with no menu action or shortcut: a row of its own
    /// History panel, which it draws itself, returns the document to an earlier version. Tell the host to
    /// look, as after a history shortcut, when a left click in the editor's window ends outside this dock
    /// (the panel's page and the dock's controls have their own hints). The panel coalesces these checks,
    /// and the host adopts only a version this session delivered.
    private func editorClicked(_ event: NSEvent) {
        guard let window, event.window === window, let editorView = superview else { return }
        // `hitTest` takes the point in its receiver's superview's coordinates (the window's without one).
        let point = editorView.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        if let hit = editorView.hitTest(point), hit.isDescendant(of: self) { return }
        onEditorClick?()
    }

    /// The window's history-key route took a shortcut while this dock was attached: tell the host to look
    /// at the history, since the menu sends no action for it.
    fileprivate func historyShortcutTaken() { onHistoryShortcut?() }

    /// Whether the editor reads this ⌘ key press as Z, naming the key the way its keymap and the menu do
    /// rather than by `charactersIgnoringModifiers`, which ignores the layout's ⌘ table: an Arabic layout
    /// gives "ظ" there for ⌘Z (and "'" for ⇧⌘Z) while the menu still takes the key as Undo. With ⌘ held,
    /// `characters` is the letter from the layout's ⌘ table ("z", "Z" with Shift; on "Dvorak – QWERTY ⌘"
    /// the QWERTY letter). Option changes `characters`, so with ⌥ the key's own letter is used. A letter
    /// outside ASCII names no key for the editor, which then reads the key where it sits: Z for the key
    /// where QWERTY has Z. A Latin letter on that key (W on AZERTY, where ⌘W closes the window) is that letter.
    static func editorReadsZ(_ event: NSEvent) -> Bool {
        let name = event.modifierFlags.contains(.option) ? event.charactersIgnoringModifiers : event.characters
        guard let name, !name.isEmpty, name.unicodeScalars.allSatisfy(\.isASCII) else {
            return event.keyCode == 6 // The ANSI Z key.
        }
        return name.lowercased() == "z"
    }

    /// Runs ⌘Z (or ⇧⌘Z) that the panel's page passed on as the editor's own key: the editor's view gets
    /// a press, its release and the modifiers held now, so its keymap decides what the shortcut does
    /// and no key stays down. Choosing the menu item instead, while AppKit's current event is still
    /// that key press, leaves Z down in the editor. False while the panel is hidden or the editor
    /// can't take keys.
    func performHistoryShortcut(redo: Bool) -> Bool {
        guard panelVisible, let window, let editorView = superview, window.isKeyWindow,
              NSApp.modalWindow == nil, window.attachedSheet == nil else { return false }
        let letter = redo ? "Z" : "z"
        let held: NSEvent.ModifierFlags = redo ? [.command, .shift] : .command
        func key(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, _ text: String, _ code: UInt16) -> NSEvent? {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: text,
                             charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
        }
        // Key code 6 is the Z key; a modifier change with key code 0 only reports the modifiers held.
        guard let down = key(.keyDown, held, letter, 6), let up = key(.keyUp, held, letter, 6),
              let modifiers = key(.flagsChanged, NSEvent.modifierFlags, "", 0) else { return false }
        editorView.keyDown(with: down)
        editorView.keyUp(with: up)
        editorView.flagsChanged(with: modifiers)
        onHistoryShortcut?()
        return true
    }

    override func layout() {
        super.layout()
        let barHeight: CGFloat = 34
        let y = max(0, bounds.height - barHeight)
        let rail = collapsed || bounds.width < Self.minimumPanelWidth
        let showPanelMenu = panelMenuAvailable && !rail
        let menuSpace: CGFloat = showPanelMenu ? 29 : 0
        toggle.frame = NSRect(x: rail ? max(0, (bounds.width - 26) / 2) : bounds.width - 60,
                              y: y + 4, width: min(26, bounds.width), height: 26)
        close.frame = NSRect(x: rail ? max(0, (bounds.width - 26) / 2) : bounds.width - 31,
                             y: rail ? max(0, y - 24) : y + 4, width: min(26, bounds.width), height: 26)
        widthButton.frame = NSRect(x: bounds.width - 89, y: y + 4, width: 26, height: 26)
        panelMenuButton.frame = NSRect(x: bounds.width - 118, y: y + 4, width: 26, height: 26)
        panelMenuButton.isHidden = !showPanelMenu
        heading.frame = NSRect(x: 12, y: y + 10, width: max(0, bounds.width - 108 - menuSpace), height: 16)
        divider.frame = NSRect(x: 0, y: 0, width: 6, height: bounds.height)
        heading.isHidden = rail || panelPicker != nil
        panelPicker?.frame = NSRect(x: 9, y: y + 5, width: max(0, bounds.width - 105 - menuSpace), height: 24)
        panelPicker?.isHidden = rail
        widthButton.isHidden = rail
        widthButton.isEnabled = wideLayoutFits || usesWideLayout
        if wideLayoutFits {
            widthButton.toolTip = widthButtonLabel
        } else if usesWideLayout {
            widthButton.toolTip = "Keep the compact layout when the PhotoCraft window gets wider"
        } else {
            widthButton.toolTip = "Widen the PhotoCraft window to use the wide panel layout"
        }
        widthButton.setAccessibilityHelp(widthButton.toolTip)
        toggle.isEnabled = panelLimit >= Self.minimumPanelWidth
        toggle.toolTip = toggle.isEnabled ? collapseButtonLabel : "Widen the PhotoCraft window to show the panel"
        toggle.setAccessibilityHelp(toggle.toolTip)
        if rail && !webView.isHidden { returnKeysToEditor(from: [webView, divider]) }
        divider.isHidden = rail
        webView.isHidden = rail
        if !rail, let minimumContentWidth {
            let available = max(0, bounds.width - 6)
            let zoom = max(0.72, min(1, available / minimumContentWidth))
            if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom }
        }
        divider.setAccessibilityValue(Int(bounds.width.rounded()))
    }

    private func refreshFrame() {
        guard let content = superview,
              let value = try? String(contentsOf: allocatedRect, encoding: .utf8),
              let rect = DockGeometry(value), let adjusted = rect.frame(in: content.bounds, flipped: content.isFlipped),
              adjusted.width >= 24 else {
            if !isHidden { returnKeysToEditor() }
            isHidden = true
            updatePanelVisibility()
            return
        }
        let limit = rect.panelLimit ?? 1200
        if panelLimit != limit {
            panelLimit = limit
            needsLayout = true
        }
        if frame != adjusted {
            frame = adjusted
            needsLayout = true
            window?.invalidateCursorRects(for: divider)
        }
        if isHidden { isHidden = false }
        if let onFirstLayout, !collapsed, adjusted.width >= Self.minimumPanelWidth {
            self.onFirstLayout = nil
            layoutSubtreeIfNeeded()
            onFirstLayout()
        }
        updatePanelVisibility()
    }

    private func updatePanelVisibility() {
        let visible = !isHidden && !collapsed && bounds.width >= Self.minimumPanelWidth
        guard visible != panelVisible else { return }
        panelVisible = visible
        onVisibilityChange(visible)
    }

    private func request(width: CGFloat) throws {
        try Data("\(Int(width.rounded()))\n".utf8).write(to: requestedWidth, options: .atomic)
        superview?.needsDisplay = true
    }

    func setPanelMenuAvailable(_ available: Bool) {
        guard panelMenuAvailable != available else { return }
        panelMenuAvailable = available
        needsLayout = true
    }

    func setMinimumContentWidth(_ width: Double) {
        minimumContentWidth = CGFloat(width)
        needsLayout = true
    }

    private func resize(to candidate: CGFloat) {
        let wide = usesWideLayout && wideLayoutFits
        let maximum = min(panelLimit, wide ? 1200 : 540)
        let minimum = min(maximum, wide ? Self.minimumWideWidth : 300)
        let next = min(maximum, max(minimum, candidate)).rounded()
        guard next != expandedWidth || wide != usesWideLayout,
              (try? request(width: next)) != nil else { return }
        if wide {
            wideWidth = next
        } else {
            compactWidth = next
            usesWideLayout = false
            configureWidthButton()
            needsLayout = true
        }
    }

    func expandForPanelRequest() {
        if collapsed { toggleCollapsed() }
    }

    @objc private func toggleCollapsed() {
        guard panelLimit >= Self.minimumPanelWidth else { return }
        let next = !collapsed
        guard (try? request(width: next ? Self.collapsedWidth : expandedWidth)) != nil else { return }
        collapsed = next
        configureToggle()
        needsLayout = true
        updatePanelVisibility()
    }

    private var collapseButtonLabel: String { collapsed ? "Expand PluginCraft panel" : "Collapse PluginCraft panel" }

    private func configureToggle() {
        toggle.image = NSImage(systemSymbolName: collapsed ? "chevron.left" : "chevron.right", accessibilityDescription: nil)
        toggle.setAccessibilityLabel(collapseButtonLabel)
    }

    @objc private func toggleWideLayout() {
        let next = !usesWideLayout
        guard !next || wideLayoutFits else { return }
        guard (try? request(width: next ? wideWidth : compactWidth)) != nil else { return }
        usesWideLayout = next
        configureWidthButton()
        needsLayout = true
    }

    private func configureWidthButton() {
        let symbol = usesWideLayout ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        widthButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        widthButton.toolTip = widthButtonLabel
        widthButton.setAccessibilityLabel(widthButtonLabel)
    }

    @objc private func closeDock() { onClose() }
}

/// The editor's menu takes ⌘Z, ⇧⌘Z and ⌥⌘Z as key equivalents and gives the editor a key press whose
/// key-up the editor's view never pairs with it, so Z stays down and the next history shortcuts read as
/// repeats. Once a dock was attached to an editor window, and until that window closes, the window's own
/// view gets these keys itself while it has the keys, like every other key: its press and release pair,
/// and the editor's keymap, text fields and shortcut recorder decide what the key does. The route stays
/// after the panel is hidden or closed, because the usual Undo and Redo come right after Apply and
/// closing the panel. The panel's page, AppKit text views, sheets and modal windows keep their own
/// routing, and so does a window that never had a panel. The route holds the window, its view and the
/// attached dock weakly, so it keeps no panel, page or host alive; one monitor serves every window.
@MainActor
final class EditorHistoryKeys: NSObject {
    static let shared = EditorHistoryKeys()

    private struct Route {
        weak var window: NSWindow?
        weak var editorView: NSView?
        weak var listener: EditorPanelDock?
    }

    private var routes: [ObjectIdentifier: Route] = [:]
    private var monitor: Any?

    /// Routes the window's history shortcuts to `editorView`; `listener` hears of each until it resigns.
    func route(_ window: NSWindow, editorView: NSView, listener: EditorPanelDock) {
        let id = ObjectIdentifier(window)
        if routes[id]?.window !== window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
        }
        routes[id] = Route(window: window, editorView: editorView, listener: listener)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
    }

    /// The dock is going away: its window keeps the route, and nothing calls the dock again.
    func resign(_ listener: EditorPanelDock) {
        for (id, route) in routes where route.listener === listener { routes[id]?.listener = nil }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        routes[ObjectIdentifier(window)] = nil
        routes = routes.filter { $0.value.window != nil }
        if routes.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window ?? NSApp.keyWindow, let route = routes[ObjectIdentifier(window)],
              route.window === window, let editorView = route.editorView, window.isKeyWindow,
              window.firstResponder === editorView, NSApp.modalWindow == nil, window.attachedSheet == nil else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.contains(.command), !modifiers.contains(.control), EditorPanelDock.editorReadsZ(event) else { return event }
        editorView.keyDown(with: event)
        if !event.isARepeat { route.listener?.historyShortcutTaken() }
        return nil
    }
}

private struct DockGeometry {
    let rect: CGRect
    let viewport: CGSize
    let panelLimit: CGFloat?

    init?(_ value: String) {
        let fields = value.split(whereSeparator: \.isWhitespace)
        let points = fields.compactMap { Double($0) }
        guard [6, 7].contains(fields.count), points.count == fields.count,
              points.allSatisfy(\.isFinite), points[0] >= 0, points[1] >= 0,
              points[2] > 0, points[3] > 0, points[4] > 0, points[5] > 0,
              points[0] + points[2] <= points[4] + 1, points[1] + points[3] <= points[5] + 1 else { return nil }
        rect = CGRect(x: points[0], y: points[1], width: points[2], height: points[3])
        viewport = CGSize(width: points[4], height: points[5])
        panelLimit = points.count == 7 ? max(0, min(1200, CGFloat(points[6]))) : nil
    }

    func frame(in bounds: CGRect, flipped: Bool) -> CGRect? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let sx = bounds.width / viewport.width
        let sy = bounds.height / viewport.height
        return CGRect(x: bounds.minX + rect.minX * sx,
                      y: flipped ? bounds.minY + rect.minY * sy : bounds.maxY - rect.maxY * sy,
                      width: rect.width * sx, height: rect.height * sy).intersection(bounds)
    }
}

@MainActor
private final class DockDivider: NSView {
    var dragStarted: (() -> Void)?
    var dragged: ((CGFloat) -> Void)?
    var stepped: ((CGFloat) -> Void)?
    private var startX: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("PluginCraft panel width")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let color = window?.firstResponder === self ? NSColor.keyboardFocusIndicatorColor : NSColor.separatorColor
        color.setFill()
        NSRect(x: 2, y: 0, width: 1, height: bounds.height).fill()
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        startX = event.locationInWindow.x
        dragStarted?()
    }

    override func mouseDragged(with event: NSEvent) { dragged?(startX - event.locationInWindow.x) }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: stepped?(24)
        case 124: stepped?(-24)
        default: super.keyDown(with: event)
        }
    }
    override func accessibilityPerformIncrement() -> Bool { stepped?(24); return true }
    override func accessibilityPerformDecrement() -> Bool { stepped?(-24); return true }
}

private struct DockError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
