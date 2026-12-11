// Driver for Tests/EditorPanelDockLayout.sh, compiled with the production Sources/EditorPanelDock.swift.
// Arguments: a work directory (the dock's request and rectangle files) and Tests/Fixtures/PanelWideLayout.html;
// a third argument keeps PNG captures there. It opens no visible window and never activates the app.
import AppKit
import WebKit

@MainActor func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    exit(1)
}

@MainActor func check(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition { fail(message()) }
}

func near(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 1) -> Bool { abs(a - b) <= tolerance }

/// The editor: chrome on the left, a canvas, and room on the right. It counts the mouse presses and key presses it gets.
@MainActor final class EditorView: NSView {
    let flippedView: Bool
    var presses: [CGPoint] = []
    var keys: [UInt16] = []
    init(size: CGSize, flipped: Bool) {
        flippedView = flipped
        super.init(frame: CGRect(origin: .zero, size: size))
        autoresizingMask = [.width, .height]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { flippedView }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { presses.append(convert(event.locationInWindow, from: nil)) }
    override func keyDown(with event: NSEvent) { keys.append(event.keyCode) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.16, alpha: 1).setFill()
        bounds.fill()
        NSColor(white: 0.24, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: min(bounds.width, 330), height: bounds.height).fill()
        NSColor(calibratedRed: 0.62, green: 0.32, blue: 0.24, alpha: 1).setFill()
        NSRect(x: 380, y: 60, width: max(0, bounds.width - 760), height: max(0, bounds.height - 120)).fill()
    }
}

final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

@MainActor final class Box<T> {
    var value: T?
    var done = false
}

/// A stand-in for the editor's dock allocation (crates/ui-egui/src/app/plugincraft_dock.rs), checked below
/// against the values of the editor's own tests: it keeps 40% of the window (at least 420 points) for
/// the canvas beside the editor's chrome, and gives a wide request the compact width while the wide
/// layout does not fit beside the canvas. It publishes the dock's rectangle in the editor's interface
/// points, top-left origin, below a 30 point bar and above a 22 point status bar. Like the editor's frame
/// (crates/ui-egui/src/app/frame.rs), it shows the dock only while `visible`: it is false while the editor's
/// own Tilt-Shift controls are open, and the editor then removes the rectangle file and keeps the request.
@MainActor final class FakeEditorDock {
    let request: URL
    let rect: URL
    let editor: NSView
    var chrome: CGFloat
    var zoom: CGFloat
    /// Interface points between the dock's right edge and the editor's right edge.
    var rightInset: CGFloat
    var visible = true
    private(set) var published: (x: CGFloat, width: CGFloat, limit: CGFloat)?

    init(request: URL, rect: URL, editor: NSView, chrome: CGFloat, zoom: CGFloat, rightInset: CGFloat) {
        self.request = request
        self.rect = rect
        self.editor = editor
        self.chrome = chrome
        self.zoom = zoom
        self.rightInset = rightInset
    }

    static func allocation(available: CGFloat, chrome: CGFloat, requested: CGFloat, zoom: CGFloat) -> (CGFloat, CGFloat)? {
        let viewport = available * zoom
        let canvas = max(viewport * 0.40, 420)
        let limit = min((viewport - chrome * zoom - canvas).rounded(.down), 1200)
        var width: CGFloat
        if limit < 180 { width = min(requested, 48) }
        else if requested >= 744 { width = limit < 744 ? 360 : requested }
        else { width = min(requested, 540) }
        width = min(width, limit)
        return width >= 24 ? (width / zoom, limit) : nil
    }

    var requested: CGFloat {
        guard let text = try? String(contentsOf: request, encoding: .utf8), let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value > 0 else { return 0 }
        return CGFloat(value)
    }

    func step() {
        let viewport = CGSize(width: editor.bounds.width / zoom, height: editor.bounds.height / zoom)
        let usable = viewport.width - rightInset
        guard visible, requested > 0, let (width, limit) = Self.allocation(available: usable, chrome: chrome, requested: requested, zoom: zoom) else {
            published = nil
            try? FileManager.default.removeItem(at: rect)
            return
        }
        let x = usable - width
        let line = [x, 30, width, viewport.height - 52, viewport.width, viewport.height, limit].map { "\(Float($0))" }.joined(separator: " ")
        if (try? String(contentsOf: rect, encoding: .utf8)) != line + "\n" {
            try? (line + "\n").write(to: rect, atomically: true, encoding: .utf8)
        }
        published = (x, width, limit)
    }

    /// The reserved dock rectangle in the editor view's native points, from the published interface points.
    var nativeDock: CGRect? {
        guard let published else { return nil }
        let y = (editor.isFlipped ? 30 : 22) * zoom
        return CGRect(x: published.x * zoom, y: y, width: published.width * zoom, height: editor.bounds.height - 52 * zoom)
    }
}

struct Scenario {
    let name: String
    let size: CGSize
    let zoom: CGFloat
    let flipped: Bool
    var chrome: CGFloat = 40 + 290 + 36
    var rightInset: CGFloat = 0
    var minimumContentWidth: Double?
    /// For the window resize checks: a width too small for the wide layout even over the editor.
    var smallWidth: CGFloat = 900
}

@MainActor final class Harness {
    let app = NSApplication.shared
    let work: URL
    let html: String
    let output: URL?
    var captures: [String] = []

    init(work: URL, html: String, output: URL?) {
        self.work = work
        self.html = html
        self.output = output
    }

    var engine: FakeEditorDock!
    var window: KeyWindow!
    var editor: EditorView!
    var web: WKWebView!
    var dock: EditorPanelDock!
    /// This dock's own visibility notices (a closed dock's already queued frame refresh may still report).
    var visibilityLog = Box<[Bool]>()
    var visibility: [Bool] { visibilityLog.value ?? [] }
    var closes = 0
    var firstLayouts = 0
    var navigations = NavigationCounter()

    func pump(_ seconds: TimeInterval = 0.02) {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            engine?.step()
            if let event = app.nextEvent(matching: .any, until: min(end, Date().addingTimeInterval(0.01)), inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
        } while Date() < end
    }

    /// Runs the run loop until `condition` holds; the limit only bounds a failure, it asserts no timing.
    func wait(_ what: @autoclosure () -> String, limit: TimeInterval = 10, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(limit)
        while !condition() {
            if Date() > end { fail("timed out waiting for \(what())") }
            pump()
        }
    }

    /// Lets the dock's frame timer and the fake editor settle on one frame.
    func settle() {
        var last = CGRect.null
        var stable = 0
        wait("the dock's frame to settle") {
            let current = dock.isHidden ? CGRect.null : dock.frame
            stable = current == last ? stable + 1 : 0
            last = current
            return stable >= 8
        }
        dock.layoutSubtreeIfNeeded()
        web.layoutSubtreeIfNeeded()
    }

    func button(_ label: String) -> NSButton? {
        dock.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label }
    }

    var divider: NSView? { dock.subviews.first { $0.accessibilityRole() == .splitter } }

    func page() -> [String: Any] {
        let box = Box<String>()
        web.evaluateJavaScript("reach()") { value, _ in
            box.value = value as? String
            box.done = true
        }
        wait("the fixture page to answer") { box.done }
        guard let text = box.value, let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { fail("the fixture page did not answer") }
        return object
    }

    func runJS(_ source: String) {
        let box = Box<Bool>()
        web.evaluateJavaScript(source) { _, _ in box.done = true }
        wait("the fixture page to run a script") { box.done }
    }

    /// Hit testing as AppKit does it for a click at `point` in the editor view.
    func hit(_ point: CGPoint) -> NSView? { hit(window: editor.convert(point, to: nil)) }

    func post(_ type: NSEvent.EventType, at windowPoint: CGPoint) {
        let event = NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                       pressure: type == .leftMouseUp ? 0 : 1)!
        // The window is never ordered in and the app never activates, so AppKit would take a press as the
        // window's activating click. Deliver it as AppKit does once a window takes clicks: the press goes to
        // the view the window's hit testing picks, and the drags and release go to that same view.
        switch type {
        case .leftMouseDown:
            pressed = hit(window: windowPoint)
            pressed?.mouseDown(with: event)
        case .leftMouseDragged: pressed?.mouseDragged(with: event)
        default:
            pressed?.mouseUp(with: event)
            pressed = nil
        }
        pump()
    }

    private var pressed: NSView?

    func hit(window point: CGPoint) -> NSView? {
        guard let content = window.contentView else { return nil }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point)
    }

    func click(editorPoint point: CGPoint) {
        let inWindow = editor.convert(point, to: nil)
        post(.leftMouseDown, at: inWindow)
        post(.leftMouseUp, at: inWindow)
    }

    func key(_ code: UInt16) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                                     isARepeat: false, keyCode: code)!
        window.sendEvent(event)
        pump()
    }

    /// A real key press and release, typed into the window as AppKit delivers it to the window's first responder.
    func press(_ characters: String, _ code: UInt16) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: characters,
                                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
            window.sendEvent(event)
        }
        pump()
    }

    var webHasKeys: Bool { (window.firstResponder as? NSView).map { $0 === web || $0.isDescendant(of: web) } == true }

    func resizeWindow(_ size: CGSize) {
        window.setContentSize(size)
        check(editor.bounds.size == size, "the editor view did not follow the window to \(size)")
        settle()
    }

    /// The panel's page sees a CSS viewport as wide as its view at its zoom, with the preview and every control in sight.
    func checkWidePage(_ name: String) {
        let state = page()
        let innerWidth = state["innerWidth"] as? Double ?? 0
        check(near(CGFloat(innerWidth) * web.pageZoom, web.bounds.width, 2),
              "\(name): the page's CSS viewport \(innerWidth) at zoom \(web.pageZoom) does not match its view width \(web.bounds.width)")
        check(innerWidth >= 720 && state["preview"] as? Bool == true && state["controls"] as? Bool == true,
              "\(name): the wide panel did not show its preview and controls: \(state)")
    }

    func checkInside(_ name: String) {
        check(editor.bounds.contains(dock.frame), "\(name): the dock \(dock.frame) leaves the editor's view \(editor.bounds)")
        for label in ["Use compact panel layout", "Use wide panel layout", "Collapse PluginCraft panel", "Expand PluginCraft panel", "Close PluginCraft panel"] {
            guard let control = button(label), !control.isHidden else { continue }
            let center = dock.convert(CGPoint(x: control.frame.midX, y: control.frame.midY), to: editor)
            check(editor.bounds.contains(dock.convert(control.frame, to: editor)) && hit(center) === control,
                  "\(name): the dock's \(label) control is not reachable at \(center): \(String(describing: hit(center)))")
        }
    }

    func capture(_ name: String) {
        guard let output else { return }
        let size = editor.bounds.size
        guard let rep = editor.bitmapImageRepForCachingDisplay(in: editor.bounds) else { fail("no capture bitmap") }
        editor.cacheDisplay(in: editor.bounds, to: rep)
        let box = Box<NSImage>()
        if !web.isHiddenOrHasHiddenAncestor {
            web.takeSnapshot(with: nil) { image, _ in
                box.value = image
                box.done = true
            }
            wait("a WebKit snapshot") { box.done }
        }
        guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: canvas) else { fail("no capture context") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        rep.draw(in: CGRect(origin: .zero, size: size))
        if let image = box.value { image.draw(in: web.convert(web.bounds, to: nil)) }
        // Annotation: the rectangle the editor reserves for the dock (dashed yellow).
        if let reserved = engine.nativeDock {
            let path = NSBezierPath(rect: editor.convert(reserved, to: nil).insetBy(dx: 1, dy: 1))
            path.lineWidth = 2
            path.setLineDash([6, 4], count: 2, phase: 0)
            NSColor.systemYellow.setStroke()
            path.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = canvas.representation(using: .png, properties: [:]) else { fail("no PNG") }
        let file = output.appendingPathComponent("\(name).png")
        do { try png.write(to: file) } catch { fail("could not write \(file.path)") }
        captures.append(file.path)
    }

    func open(_ scenario: Scenario) throws {
        let rect = work.appendingPathComponent("dock-rect-\(scenario.name)")
        let request = work.appendingPathComponent("dock-width-\(scenario.name)")
        setenv("PLUGINCRAFT_HOST_DOCK_FILE", request.path, 1)
        setenv("PLUGINCRAFT_HOST_DOCK_RECT_FILE", rect.path, 1)
        editor = EditorView(size: scenario.size, flipped: scenario.flipped)
        window = KeyWindow(contentRect: editor.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor
        engine = FakeEditorDock(request: request, rect: rect, editor: editor, chrome: scenario.chrome, zoom: scenario.zoom,
                                rightInset: scenario.rightInset)
        web = WKWebView(frame: .zero)
        navigations = NavigationCounter()
        web.navigationDelegate = navigations
        let log = Box<[Bool]>()
        visibilityLog = log
        closes = 0
        firstLayouts = 0
        let html = self.html
        dock = try EditorPanelDock(webView: web, title: "Fixture", panelPicker: nil, panelMenuButton: NSButton(), onFirstLayout: { [unowned self] in
            firstLayouts += 1
            web.loadHTMLString(html, baseURL: nil)
        }, onVisibilityChange: { log.value = (log.value ?? []) + [$0] }, onClose: { [unowned self] in
            closes += 1
            dock.detach()
        })
        dock.attach(to: editor)
        if let width = scenario.minimumContentWidth { dock.setMinimumContentWidth(width) }
        // The page loads once the editor shows the panel; with only the editor's rail it never does.
        wait("\(scenario.name): the editor's dock") { engine.published != nil && !dock.isHidden }
        guard (engine.nativeDock?.width ?? 0) >= 180 else {
            settle()
            check(navigations.finished == 0 && firstLayouts == 0, "\(scenario.name): the rail loaded the page")
            return
        }
        wait("\(scenario.name): the fixture page to load (dock \(dock.frame), hidden \(dock.isHidden), editor \(String(describing: engine.published)))") {
            navigations.finished == 1
        }
        settle()
    }
}

@MainActor final class NavigationCounter: NSObject, WKNavigationDelegate {
    var finished = 0
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished += 1 }
}

@MainActor func checkEngineStandIn() {
    let chrome: CGFloat = 40 + 290 + 36
    for (viewport, width, limit) in [(1024.0, 238.0, 238.0), (1280.0, 360.0, 402.0), (1440.0, 360.0, 498.0)] as [(CGFloat, CGFloat, CGFloat)] {
        for requested in [360.0, 960.0] as [CGFloat] {
            let result = FakeEditorDock.allocation(available: viewport, chrome: chrome, requested: requested, zoom: 1)
            check(result?.0 == width && result?.1 == limit, "the editor stand-in gives \(String(describing: result)) at \(viewport)")
        }
    }
    check(FakeEditorDock.allocation(available: 1920, chrome: chrome, requested: 960, zoom: 1).map { [$0.0, $0.1] } == [786, 786],
          "the editor stand-in differs at 1920")
    check(FakeEditorDock.allocation(available: 2560, chrome: chrome, requested: 960, zoom: 1).map { [$0.0, $0.1] } == [960, 1170],
          "the editor stand-in differs at 2560")
    check(FakeEditorDock.allocation(available: 800, chrome: chrome, requested: 360, zoom: 1) == nil, "the editor stand-in differs at 800")
}

/// A laptop window: the editor gives the wide request the compact width, and the wide layout opens over part of it.
@MainActor func laptop(_ h: Harness, _ s: Scenario) throws {
    try h.open(s)
    guard let reserved = h.engine.nativeDock, let limit = h.engine.published?.limit else { fail("\(s.name): the editor shows no dock") }
    check(limit < 744 && limit >= 180, "\(s.name): the scenario is not a laptop dock (limit \(limit))")
    check(near(h.dock.frame.minX, reserved.minX) && near(h.dock.frame.width, reserved.width) && near(h.dock.frame.minY, reserved.minY)
          && near(h.dock.frame.height, reserved.height), "\(s.name): the compact dock \(h.dock.frame) is not the editor's rectangle \(reserved)")
    let narrow = h.page()
    check(narrow["preview"] as? Bool == false && narrow["controls"] as? Bool == true,
          "\(s.name): the compact fixture should hide its preview and keep its controls: \(narrow)")
    h.capture("\(s.name)-1-compact")
    // The user's chosen settings, which no layout change may lose.
    h.runJS("document.getElementById('strength').value = 73; document.getElementById('mono').checked = true; 0")

    guard let wide = h.button("Use wide panel layout") else { fail("\(s.name): no wide layout button") }
    check(!wide.isHidden && wide.isEnabled, "\(s.name): the wide layout button is disabled (\(wide.toolTip ?? "")) with the window's view \(s.size) wide")
    check(wide.toolTip?.contains("canvas") == true && wide.accessibilityHelp() == wide.toolTip,
          "\(s.name): the wide layout button does not say it covers the canvas: \(wide.toolTip ?? "")")
    h.window.makeFirstResponder(h.editor)
    wide.performClick(nil)
    h.settle()
    check(h.window.firstResponder === wide, "\(s.name): opening the overlay left keyboard focus in the covered editor")

    let room = (reserved.maxX - h.editor.bounds.minX).rounded(.down)
    let expected = min(960, room)
    guard let after = h.engine.nativeDock else { fail("\(s.name): the editor dropped the dock") }
    check(h.engine.requested == 960, "\(s.name): the dock requested \(h.engine.requested) for its wide layout")
    check(near(after.width, reserved.width), "\(s.name): the editor's reserved dock changed from \(reserved.width) to \(after.width)")
    check(near(h.dock.frame.width, expected) && near(h.dock.frame.maxX, after.maxX) && near(h.dock.frame.minY, after.minY)
          && near(h.dock.frame.height, after.height),
          "\(s.name): the wide dock \(h.dock.frame) is not \(expected) points wide from the reserved dock's right edge \(after)")
    check(h.dock.frame.width > reserved.width + 300, "\(s.name): the dock did not grow (\(reserved.width) to \(h.dock.frame.width))")
    h.checkInside(s.name)
    h.checkWidePage(s.name)
    guard let compact = h.button("Use compact panel layout") else { fail("\(s.name): the wide dock offers no compact layout") }
    check(compact.isEnabled && compact.toolTip?.contains("canvas") == true, "\(s.name): the compact button does not explain the overlay: \(compact.toolTip ?? "")")

    // Over the canvas, the dock takes the clicks: the editor gets none, and the page gets a real AppKit click on Apply.
    let covered = CGPoint(x: (h.dock.frame.minX + after.minX) / 2, y: h.dock.frame.midY)
    check(h.hit(covered).map { $0 === h.dock || $0.isDescendant(of: h.dock) } == true, "\(s.name): the covered canvas does not hit test to the dock")
    let pressesBefore = h.editor.presses.count
    let state = h.page()
    guard let apply = state["apply"] as? [Double], apply.count == 2 else { fail("\(s.name): no Apply button position") }
    let zoom = h.web.pageZoom
    let local = CGPoint(x: CGFloat(apply[0]) * zoom, y: h.web.isFlipped ? CGFloat(apply[1]) * zoom : h.web.bounds.height - CGFloat(apply[1]) * zoom)
    let applyInWindow = h.web.convert(local, to: nil)
    h.post(.leftMouseDown, at: applyInWindow)
    h.post(.leftMouseUp, at: applyInWindow)
    h.wait("the page to take the click on Apply") { (h.page()["pointerTargets"] as? [String] ?? []).contains("apply-click") }
    h.click(editorPoint: covered)
    check(h.editor.presses.count == pressesBefore, "\(s.name): a click on the wide dock over the canvas reached the editor")
    h.capture("\(s.name)-2-wide-over-canvas")

    // Resizing with the keyboard and the pointer stays between the wide minimum and the editor's view.
    guard let divider = h.divider else { fail("\(s.name): no width divider") }
    for _ in 0..<40 { _ = divider.accessibilityPerformIncrement() }
    h.settle()
    check(near(h.dock.frame.width, min(1200, room)) && h.editor.bounds.contains(h.dock.frame),
          "\(s.name): growing with the keyboard gave \(h.dock.frame), not \(min(1200, room)) inside the editor")
    h.window.makeFirstResponder(divider)
    for _ in 0..<40 { h.key(124) }
    h.settle()
    check(near(h.dock.frame.width, 744) && near(h.dock.frame.maxX, after.maxX), "\(s.name): shrinking with arrows gave \(h.dock.frame), not 744")
    h.checkWidePage("\(s.name) at 744")
    let grip = h.dock.convert(CGPoint(x: divider.frame.midX, y: divider.frame.midY), to: nil)
    h.post(.leftMouseDown, at: grip)
    h.post(.leftMouseDragged, at: CGPoint(x: grip.x - 5000, y: grip.y))
    h.post(.leftMouseUp, at: CGPoint(x: grip.x - 5000, y: grip.y))
    h.settle()
    check(near(h.dock.frame.width, min(1200, room)) && h.editor.bounds.contains(h.dock.frame),
          "\(s.name): dragging far left gave \(h.dock.frame), not \(min(1200, room)) inside the editor")
    let grip2 = h.dock.convert(CGPoint(x: divider.frame.midX, y: divider.frame.midY), to: nil)
    h.post(.leftMouseDown, at: grip2)
    h.post(.leftMouseDragged, at: CGPoint(x: grip2.x + 160, y: grip2.y))
    h.post(.leftMouseUp, at: CGPoint(x: grip2.x + 160, y: grip2.y))
    h.settle()
    let remembered = h.dock.frame.width
    check(near(remembered, min(1200, room) - 160) && remembered >= 744, "\(s.name): dragging right by 160 gave \(remembered)")
    h.checkInside("\(s.name) after resizing")

    // Collapse and expand: the rail releases the canvas; expanding restores the remembered wide width.
    h.window.makeFirstResponder(h.button("Use compact panel layout"))
    h.button("Collapse PluginCraft panel")?.performClick(nil)
    h.settle()
    check(h.window.firstResponder === h.editor, "\(s.name): collapse left keyboard focus on its hidden layout button")
    check(h.dock.frame.width <= 48.5 && h.engine.requested == 48, "\(s.name): collapsing left \(h.dock.frame)")
    let pressesCollapsed = h.editor.presses.count
    h.click(editorPoint: covered)
    check(h.editor.presses.count == pressesCollapsed + 1, "\(s.name): the collapsed dock still took clicks over the canvas")
    h.checkInside("\(s.name) collapsed")
    h.dock.expandForPanelRequest()
    h.settle()
    check(near(h.dock.frame.width, remembered) && near(h.dock.frame.maxX, after.maxX), "\(s.name): expanding gave \(h.dock.frame), not \(remembered)")
    h.checkWidePage("\(s.name) expanded")

    // Back to the compact layout: the dock is the editor's rectangle again and the canvas takes its clicks.
    h.button("Use compact panel layout")?.performClick(nil)
    h.settle()
    guard let compactDock = h.engine.nativeDock else { fail("\(s.name): no compact dock") }
    check(h.dock.frame == compactDock.intersection(h.editor.bounds) || (near(h.dock.frame.minX, compactDock.minX) && near(h.dock.frame.width, compactDock.width)),
          "\(s.name): the compact dock \(h.dock.frame) is not the editor's \(compactDock)")
    let pressesCompact = h.editor.presses.count
    h.click(editorPoint: covered)
    check(h.editor.presses.count == pressesCompact + 1, "\(s.name): the compact dock still took clicks over the canvas")
    let final = h.page()
    check(final["strength"] as? String == "73" && final["mono"] as? Bool == true && final["loads"] as? Int == 1,
          "\(s.name): the page lost its settings or reloaded: \(final)")
    check(h.navigations.finished == 1 && h.firstLayouts == 1 && h.closes == 0, "\(s.name): the page reloaded or the dock closed while resizing")
    check(h.visibility == [true, false, true], "\(s.name): visibility notices were \(h.visibility)")
    h.button("Close PluginCraft panel")?.performClick(nil)
    check(h.closes == 1 && h.dock.superview == nil, "\(s.name): closing called the host \(h.closes) times")
    h.window.close()
}

/// The window changes size while the wide layout is chosen: smaller than the wide layout can use, back, to a
/// desktop where the editor docks it beside the canvas, and back to the laptop size.
@MainActor func windowResize(_ h: Harness, _ s: Scenario) throws {
    try h.open(s)
    h.runJS("document.getElementById('strength').value = 12; 0")
    guard let wide = h.button("Use wide panel layout"), wide.isEnabled else { fail("\(s.name): the wide layout button is disabled") }
    wide.performClick(nil)
    h.settle()
    let laptopWidth = h.dock.frame.width
    check(laptopWidth >= 744, "\(s.name): no wide dock at \(s.size)")

    // Too small for any wide layout: the editor's own dock (compact or its rail) is back, with the compact
    // page's controls reachable, and the button keeps the wide choice for a larger window.
    let smallSize = CGSize(width: s.smallWidth, height: s.size.height)
    h.resizeWindow(smallSize)
    guard let small = h.engine.nativeDock else { fail("\(s.name): no dock at \(smallSize)") }
    let railed = small.width < 180
    check(near(h.dock.frame.width, small.width) && near(h.dock.frame.minX, small.minX), "\(s.name): at \(smallSize) the dock stayed over the editor: \(h.dock.frame)")
    if let keep = h.button("Use compact panel layout"), !keep.isHidden {
        check(keep.isEnabled && keep.toolTip == "Keep the compact layout when the PhotoCraft window gets wider",
              "\(s.name): at \(smallSize) the layout button says \(keep.toolTip ?? "")")
    }
    if !h.web.isHidden {
        let state = h.page()
        check(state["controls"] as? Bool == true, "\(s.name): at \(smallSize) the compact controls are not reachable: \(state)")
    }
    h.checkInside("\(s.name) at \(smallSize)")
    h.capture("\(s.name)-1-small")

    h.resizeWindow(s.size)
    check(near(h.dock.frame.width, laptopWidth), "\(s.name): growing back gave \(h.dock.frame), not the wide \(laptopWidth)")
    h.checkWidePage("\(s.name) grown back")

    // A desktop window: the editor docks the wide layout itself, and the dock is exactly its rectangle.
    h.resizeWindow(CGSize(width: 2560, height: 1440))
    guard let desktop = h.engine.nativeDock, let limit = h.engine.published?.limit else { fail("\(s.name): no desktop dock") }
    check(limit >= 744 && near(desktop.width, 960 * 1) && near(h.dock.frame.minX, desktop.minX) && near(h.dock.frame.width, desktop.width),
          "\(s.name): on the desktop the dock \(h.dock.frame) is not the editor's wide dock \(desktop)")
    check(h.button("Use compact panel layout")?.toolTip == "Use compact panel layout", "\(s.name): the desktop button changed its help")
    h.checkWidePage("\(s.name) desktop")
    h.capture("\(s.name)-2-desktop-docked")

    h.resizeWindow(s.size)
    check(near(h.dock.frame.width, laptopWidth) && h.editor.bounds.contains(h.dock.frame), "\(s.name): back on the laptop the dock is \(h.dock.frame)")
    h.checkInside("\(s.name) back")
    let state = h.page()
    check(state["strength"] as? String == "12" && state["loads"] as? Int == 1 && h.navigations.finished == 1 && h.closes == 0,
          "\(s.name): resizing the window reloaded the page or lost its settings: \(state)")
    // Only the editor's rail at the small size hides the page; it shows again once the window grows.
    check(h.visibility == (railed ? [true, false, true] : [true]), "\(s.name): resizing the window gave visibility \(h.visibility)")
    h.dock.detach()
    h.window.close()
}

/// The editor's own Tilt-Shift controls: while they are open the editor withdraws the dock's rectangle
/// (crates/ui-egui/src/app/frame.rs shows the dock only while `!tilt_controls_open`) and publishes the same
/// one again when Cancel or OK closes them. The panel's page has an unsaved draft and the keys: once the
/// dock's own frame timer finds no rectangle, the dock must hide and give the keys to the editor's view (the
/// modal's Escape or Return goes there, not into the hidden page), and once the rectangle is back it must show
/// the same page with its draft, without a reload, a new page or a close, and leave the keys out of the page.
@MainActor func tiltShiftHandoff(_ h: Harness, _ s: Scenario, wide: Bool) throws {
    try h.open(s)
    let name = "\(s.name)-\(wide ? "wide" : "compact")"
    if wide {
        guard let button = h.button("Use wide panel layout"), button.isEnabled else { fail("\(name): the wide layout button is disabled") }
        button.performClick(nil)
        h.settle()
        guard let reserved = h.engine.nativeDock else { fail("\(name): the editor shows no dock") }
        check(h.dock.frame.width >= 744 && h.dock.frame.width > reserved.width + 300 && h.editor.bounds.contains(h.dock.frame),
              "\(name): the wide layout does not lie over the editor: \(h.dock.frame), reserved \(reserved)")
        h.checkWidePage(name)
    } else {
        guard let reserved = h.engine.nativeDock else { fail("\(name): the editor shows no dock") }
        check(near(h.dock.frame.minX, reserved.minX) && near(h.dock.frame.width, reserved.width) && reserved.width < 744,
              "\(name): the compact dock \(h.dock.frame) is not the editor's \(reserved)")
    }
    let rectFile = h.engine.rect
    let request = h.engine.requested
    check(request == (wide ? 960 : 360), "\(name): the dock requested \(request)")
    h.runJS("document.getElementById('strength').value = 61; 0")
    let first = h.page()
    guard let token = first["token"] as? String, !token.isEmpty else { fail("\(name): the page has no document token: \(first)") }
    var draft = ""
    for (cycle, (label, modalKey, modalCode, typed, typedCode)) in [("Cancel", "\u{1b}", UInt16(53), "a", UInt16(0)),
                                                                     ("OK", "\r", UInt16(36), "b", UInt16(11))].enumerated() {
        let step = "\(name) \(label)"
        // The user is typing an unsaved draft into the page's field: real key presses through the window.
        h.window.makeFirstResponder(h.web)
        h.runJS("document.getElementById('draft').focus(); 0")
        check(h.webHasKeys, "\(step): the page did not take the keys: \(String(describing: h.window.firstResponder))")
        h.press(typed, typedCode)
        draft += typed
        h.wait("\(step): the typed draft \(draft) to reach the page's field", limit: 5) { h.page()["draft"] as? String == draft }
        let before = h.page()
        check(before["active"] as? String == "draft" && h.webHasKeys, "\(step): the draft field does not have the keys: \(before)")
        let frame = h.dock.frame
        let visibility = h.visibility
        let editorKeys = h.editor.keys
        let pageKeys = before["draftKeys"] as? [String] ?? []
        check(pageKeys.count == cycle + 1, "\(step): the page saw keys \(pageKeys)")

        // The editor opens its Tilt-Shift controls: it removes the rectangle and keeps the dock's request.
        h.engine.visible = false
        h.pump()
        check(!FileManager.default.fileExists(atPath: rectFile.path) && h.engine.requested == request,
              "\(step): the editor did not withdraw only the rectangle")
        h.wait("\(step): the dock's frame timer to hide the dock without the editor's rectangle", limit: 2) { h.dock.isHidden }
        check(h.window.firstResponder === h.editor,
              "\(step): the hidden dock kept the keys in \(String(describing: h.window.firstResponder)), not the editor's view")
        check(h.web.isHiddenOrHasHiddenAncestor && h.dock.superview === h.editor && h.closes == 0,
              "\(step): the hidden dock left the page in sight, detached or closed")
        check(h.visibility == visibility + [false], "\(step): hiding gave visibility \(h.visibility)")
        let hidden = h.page()
        check(hidden["token"] as? String == token && hidden["draft"] as? String == draft && hidden["loads"] as? Int == 1,
              "\(step): the hidden page lost its draft or was replaced: \(hidden)")
        // The modal's key goes to the editor's view, and a click where the panel was reaches the canvas.
        h.press(modalKey, modalCode)
        check(h.editor.keys == editorKeys + [modalCode], "\(step): the editor got keys \(h.editor.keys), not its \(label) key \(modalCode)")
        let presses = h.editor.presses.count
        h.click(editorPoint: CGPoint(x: frame.midX, y: frame.midY))
        check(h.editor.presses.count == presses + 1, "\(step): a click where the hidden dock was did not reach the editor")
        let afterKey = h.page()
        check(afterKey["draft"] as? String == draft && afterKey["draftKeys"] as? [String] ?? [] == pageKeys,
              "\(step): the editor's \(label) key reached the hidden page: \(afterKey)")
        h.capture("\(name)-\(cycle + 1)-\(label.lowercased())-tilt-shift-open")

        // Cancel or OK closes the controls: the editor publishes the same rectangle again.
        h.engine.visible = true
        h.wait("\(step): the dock to show again with the editor's rectangle", limit: 2) { !h.dock.isHidden }
        h.settle()
        check(near(h.dock.frame.minX, frame.minX) && near(h.dock.frame.minY, frame.minY) && near(h.dock.frame.width, frame.width)
              && near(h.dock.frame.height, frame.height), "\(step): the dock came back at \(h.dock.frame), not \(frame)")
        check(h.engine.requested == request && h.visibility == visibility + [false, true],
              "\(step): showing again requested \(h.engine.requested) with visibility \(h.visibility)")
        let after = h.page()
        check(after["token"] as? String == token && after["draft"] as? String == draft && after["strength"] as? String == "61"
              && after["loads"] as? Int == 1 && after["draftKeys"] as? [String] ?? [] == pageKeys,
              "\(step): the page came back changed or replaced: \(after)")
        check(h.navigations.finished == 1 && h.firstLayouts == 1 && h.closes == 0,
              "\(step): the page navigated \(h.navigations.finished) times, laid out first \(h.firstLayouts) times or closed \(h.closes) times")
        if wide {
            // Over the editor, the dock keeps a visible way back to compact focused (as when the overlay first opens), not the page.
            check(h.window.firstResponder === h.button("Use compact panel layout"),
                  "\(step): the returning wide overlay left the keys in \(String(describing: h.window.firstResponder))")
            h.checkWidePage("\(step) shown again")
            h.checkInside("\(step) shown again")
        } else {
            check(h.window.firstResponder === h.editor,
                  "\(step): the returning compact dock took the keys from the editor: \(String(describing: h.window.firstResponder))")
        }
        h.capture("\(name)-\(cycle + 1)-\(label.lowercased())-shown-again")
    }
    h.button("Close PluginCraft panel")?.performClick(nil)
    check(h.closes == 1 && h.dock.superview == nil, "\(name): closing called the host \(h.closes) times")
    h.window.close()
}

/// A desktop window keeps the ordinary docked wide layout: the dock is the editor's rectangle.
@MainActor func desktop(_ h: Harness, _ s: Scenario) throws {
    try h.open(s)
    guard let wide = h.button("Use wide panel layout") else { fail("\(s.name): no wide layout button") }
    check(wide.isEnabled && wide.toolTip == "Use wide panel layout", "\(s.name): the desktop button says \(wide.toolTip ?? "")")
    h.window.makeFirstResponder(h.editor)
    wide.performClick(nil)
    h.settle()
    check(h.window.firstResponder === h.editor, "\(s.name): ordinary docked expansion unexpectedly moved editor focus")
    guard let docked = h.engine.nativeDock else { fail("\(s.name): no dock") }
    check(docked.width >= 744 && near(h.dock.frame.minX, docked.minX) && near(h.dock.frame.width, docked.width),
          "\(s.name): the desktop wide dock \(h.dock.frame) is not the editor's \(docked)")
    h.checkWidePage(s.name)
    h.checkInside(s.name)
    h.capture("\(s.name)-wide-docked")
    h.dock.detach()
    h.window.close()
}

/// Too little room for the wide layout even over the editor: the button stays disabled and says why.
@MainActor func tiny(_ h: Harness, _ s: Scenario) throws {
    try h.open(s)
    guard let reserved = h.engine.nativeDock else { fail("\(s.name): no dock") }
    if reserved.width < 180 {
        check(h.button("Use wide panel layout")?.isHidden == true, "\(s.name): the rail shows a layout button")
        check(h.button("Collapse PluginCraft panel")?.isEnabled == false, "\(s.name): the rail can expand into no room")
    } else {
        guard let wide = h.button("Use wide panel layout") else { fail("\(s.name): no wide layout button") }
        check(!wide.isEnabled && wide.toolTip == "Widen the PhotoCraft window to use the wide panel layout",
              "\(s.name): the tiny window's layout button is enabled or says \(wide.toolTip ?? "")")
        wide.performClick(nil)
        h.settle()
        check(h.engine.requested == 360 && near(h.dock.frame.width, reserved.width), "\(s.name): the disabled button changed the dock")
        let state = h.page()
        check(state["controls"] as? Bool == true, "\(s.name): the compact controls are not reachable: \(state)")
    }
    h.checkInside(s.name)
    h.capture("\(s.name)-honest")
    h.dock.detach()
    h.window.close()
}

@MainActor func run() throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let arguments = CommandLine.arguments
    guard arguments.count >= 3 else { fail("usage: driver <work> <fixture.html> [captures]") }
    let work = URL(fileURLWithPath: arguments[1])
    let html = try String(contentsOf: URL(fileURLWithPath: arguments[2]), encoding: .utf8)
    let output = arguments.count > 3 ? URL(fileURLWithPath: arguments[3]) : nil
    if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
    checkEngineStandIn()
    let h = Harness(work: work, html: html, output: output)
    try laptop(h, Scenario(name: "laptop-1280x720", size: CGSize(width: 1280, height: 720), zoom: 1, flipped: false))
    try laptop(h, Scenario(name: "laptop-1440x900-flipped-rail", size: CGSize(width: 1440, height: 900), zoom: 1, flipped: true, rightInset: 36))
    try laptop(h, Scenario(name: "laptop-1024x768", size: CGSize(width: 1024, height: 768), zoom: 1, flipped: false))
    try laptop(h, Scenario(name: "zoom150-1280x800-flipped", size: CGSize(width: 1280, height: 800), zoom: 1.5, flipped: true,
                           minimumContentWidth: 720))
    try windowResize(h, Scenario(name: "resize-1280x720", size: CGSize(width: 1280, height: 720), zoom: 1, flipped: false))
    try windowResize(h, Scenario(name: "resize-1000x700-no-chrome", size: CGSize(width: 1000, height: 700), zoom: 1, flipped: true,
                                 chrome: 0, smallWidth: 700))
    try tiltShiftHandoff(h, Scenario(name: "tiltshift-1280x720", size: CGSize(width: 1280, height: 720), zoom: 1, flipped: false), wide: false)
    try tiltShiftHandoff(h, Scenario(name: "tiltshift-1440x900-flipped-rail", size: CGSize(width: 1440, height: 900), zoom: 1, flipped: true,
                                     rightInset: 36), wide: true)
    try desktop(h, Scenario(name: "desktop-1920x1080", size: CGSize(width: 1920, height: 1080), zoom: 1, flipped: false))
    try tiny(h, Scenario(name: "tiny-700x600-no-chrome", size: CGSize(width: 700, height: 600), zoom: 1, flipped: false, chrome: 0))
    try tiny(h, Scenario(name: "tiny-zoom150-1024x768", size: CGSize(width: 1024, height: 768), zoom: 1.5, flipped: false))
    for path in h.captures { print("capture: \(path)") }
    print("On laptop windows (1280x720, 1440x900, 1024x768, 150% interface zoom, flipped and unflipped) the enabled wide layout button opened the panel's real wide viewport over part of the editor, inside the editor's view with its controls reachable; keyboard and pointer resizing stayed in bounds; collapse, compact and window resizing gave the editor's own dock and clicks back without reloading the page; desktop windows kept the docked wide layout and tiny windows kept the honest disabled button. While the editor withdrew the dock's rectangle for its Tilt-Shift controls (twice, Cancel then OK), the compact and wide docks hid, gave the keys from the page's focused draft to the editor's view, and came back with the same page and draft without a reload or close.")
}

MainActor.assumeIsolated { do { try run() } catch { fail("\(error)") } }
