import AppKit
import CoreVideo
import Darwin
import UniformTypeIdentifiers
import Vision
import WebKit

/// One panel operation's notice. Native errors arrive before the SDK observes the rejection;
/// a later callback wrapper must not replace that first cause, nor may an old owner clear it.
struct PanelActionNoticeState {
    enum Update: Equatable {
        case ignore
        case clear
        case show(String)
        case status(String)
    }

    private var owner: Int64?
    private var ended = false
    private var firstFailure: String?

    mutating func receive(_ parameters: [String: Any]) throws -> Update {
        guard let rawOwner = parameters["transaction"], case .integer(let owner) = try JSONValue(shallow: rawOwner),
              owner > 0, owner <= 9_007_199_254_740_991,
              let phase = parameters["phase"] as? String,
              parameters.keys.allSatisfy({ ["transaction", "phase", "message", "reason"].contains($0) }) else {
            throw PanelError("Invalid panel operation notice.")
        }
        switch phase {
        case "begin", "succeeded":
            guard parameters["message"] == nil, parameters["reason"] == nil else { throw PanelError("Invalid panel operation notice.") }
            return phase == "begin" ? begin(owner) : succeed(owner)
        case "cancelled":
            guard parameters["message"] == nil, let reason = parameters["reason"] as? String,
                  ["historyChanged", "userCancelled"].contains(reason) else {
                throw PanelError("Invalid panel cancellation notice.")
            }
            guard self.owner == owner, !ended else { return .ignore }
            ended = true
            // A cancellation must never replace a native failure already shown by this operation.
            guard firstFailure == nil else { return .ignore }
            return reason == "historyChanged"
                ? .status("PhotoCraft history was restored. Choose the preset again.") : .clear
        case "failed":
            guard let message = parameters["message"] as? String, !message.isEmpty,
                  message.utf8.count <= 2 * 1_024, message.utf16.count <= 480, parameters["reason"] == nil else {
                throw PanelError("Invalid panel operation failure notice.")
            }
            return fail(owner, message: message)
        default: throw PanelError("Invalid panel operation notice phase.")
        }
    }

    mutating func begin(_ next: Int64) -> Update {
        guard next > 0, owner.map({ next > $0 }) ?? true else { return .ignore }
        owner = next
        ended = false
        firstFailure = nil
        return .clear
    }

    mutating func fail(_ current: Int64, message: String) -> Update {
        guard owner == current, !ended else { return .ignore }
        ended = true
        guard firstFailure == nil else { return .ignore }
        firstFailure = message
        return .show(message)
    }

    mutating func succeed(_ current: Int64) -> Update {
        guard owner == current, !ended else { return .ignore }
        ended = true
        firstFailure = nil
        return .clear
    }

    mutating func nativeFailure(_ message: String) -> String {
        guard owner != nil, !ended else { return message }
        if let firstFailure { return firstFailure }
        firstFailure = message
        return message
    }
}

struct UXPPanelHost {
    static let maxPixels = UXPPixels.maxPixelCount
    let panel: CCXPackage.Panel

    struct DocumentInfo: Encodable, Sendable {
        let name: String
        let layerName: String
        let zoom: Double?
    }

    func apply(input: URL, output: URL) throws -> Bool {
        let image = try UXPPixels(input: input)
        let result = PanelResult()
        let panel = panel
        DispatchQueue.main.async {
            PanelWindow(panel: panel, image: image) { result.finish($0) }.open()
        }
        guard let rgba = try result.wait() else { return false }
        try image.save(rgba: rgba, output: output)
        return true
    }

    func openEmbedded(session: PhotoCraftBridge.LayerSession, editorWindowNumber: Int,
                      onClose: @escaping @MainActor (Error?) -> Void) throws {
        let image = try UXPPixels(input: session.input)
        let panel = panel
        let document = DocumentInfo(name: session.documentName, layerName: session.sourceName, zoom: session.sourceZoom)
        let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/PhotoCraft")
        let source = session.actionSource()
        let editorDestinationKey = session.editorDestinationKey()
        let editableLayer: NativeActionWorkspace.EditableLayer?
        // Undo and Redo in the editor can return to a version this session delivered. Follow it
        // by opening the re-exported effect the same way the next Apply's worker will.
        let synchronizeHistory: (@Sendable () throws -> PhotoCraftBridge.LayerSession.HistorySync)? =
            session.supportsEditable && !session.usesComposite ? { @Sendable in
                try session.synchronizeHistory { source in
                    let workspace = try NativeActionWorkspace(executable: executable, source: source)
                    let state = try workspace.perform([:], command: "begin").result?.state
                    return .init(layer: try NativeActionWorkspace.EditableLayer(state: state), state: state)
                }
            } : nil
        if source.layerIndex != nil {
            let workspace = try NativeActionWorkspace(executable: executable, source: source)
            let answer = try workspace.perform([:], command: "begin")
            editableLayer = try NativeActionWorkspace.EditableLayer(state: answer.result?.state)
        } else {
            editableLayer = nil
        }
        DispatchQueue.main.async {
            PanelWindow(panel: panel, image: image, resolution: session.resolution, document: document,
                        sourceContext: session.sourceContext, editorWindowNumber: editorWindowNumber,
                        editableLayer: editableLayer, editorDestinationKey: editorDestinationKey,
                        supportsEditable: session.supportsEditable, usesComposite: session.usesComposite,
                        actionSource: { session.actionSource() }, synchronizeHistory: synchronizeHistory, apply: { rgba in
                defer { try? FileManager.default.removeItem(at: session.output) }
                try image.save(rgba: rgba, output: session.output)
                try session.apply()
            }, applyActionResult: { answer in
                try session.applyNative(answer)
            }, placeAsset: { asset in
                try session.placeAsset(asset)
            }) { outcome in
                switch outcome {
                case .success: onClose(nil)
                case .failure(let error): onClose(error)
                }
            }.open()
        }
    }
}

private struct PanelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class PanelStorageUpload {
    private let directory: Int32
    private let destination: String
    private let temporary = ".plugincraft-\(UUID().uuidString).tmp"
    private let file: FileHandle
    private let size: Int
    private var written = 0

    init(directory: Int32, destination: String, size: Int) throws {
        self.destination = destination
        self.size = size
        self.directory = fcntl(directory, F_DUPFD_CLOEXEC, 0)
        guard self.directory >= 0 else { throw PanelError("The panel data folder could not be opened.") }
        let descriptor = openat(self.directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            Darwin.close(self.directory)
            throw PanelError("The panel file could not be created.")
        }
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    deinit {
        try? file.close()
        _ = unlinkat(directory, temporary, 0)
        Darwin.close(directory)
    }

    func append(_ bytes: Data, at offset: Int) throws {
        guard offset == written, !bytes.isEmpty, bytes.count <= size - written else {
            throw PanelError("Invalid panel file chunk.")
        }
        try file.write(contentsOf: bytes)
        written += bytes.count
    }

    func finish() throws {
        guard written == size else { throw PanelError("The panel file write is incomplete.") }
        try file.close()
        guard renameat(directory, temporary, directory, destination) == 0 else {
            throw PanelError("The panel file could not be saved.")
        }
    }
}

// The result is written once on the main actor before the background waiter wakes.
private final class PanelResult: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private var value: Result<Data?, Error>?

    @MainActor func finish(_ result: Result<Data?, Error>) {
        value = result
        ready.signal()
    }

    func wait() throws -> Data? {
        ready.wait()
        guard let value else { throw PanelError("The UXP panel did not return a result.") }
        return try value.get()
    }
}

@MainActor
private final class PanelWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private static let scheme = "plugincraft"
    private static let chunkLimit = 256 * 1_024
    private static let fileChunkLimit = 1_024 * 1_024
    private static let webStorageLimit = 256 * 1_024
    private static let webStorageFile = ".browser-local-storage.json"
    nonisolated private static let textLimit = 2 * 1_024 * 1_024
    nonisolated private static let binaryLimit = 64 * 1_024 * 1_024
    private let panel: CCXPackage.Panel
    private let width: Int
    private let height: Int
    private let dpi: Double
    private let document: UXPPanelHost.DocumentInfo?
    private let sourceContext: (label: String, help: String)?
    private let pixels: Data
    private let editorWindowNumber: Int?
    private let editableLayer: NativeActionWorkspace.EditableLayer?
    private let editorDestinationKey: String?
    private let supportsEditable: Bool
    private let usesComposite: Bool
    private let actionSource: (@Sendable () -> NativeActionWorkspace.Source)?
    private let synchronizeHistory: (@Sendable () throws -> PhotoCraftBridge.LayerSession.HistorySync)?
    private let actionExecutable: URL?
    private let apply: (@Sendable (Data) throws -> Void)?
    private let applyActionResult: (@Sendable (NativeActionWorkspace.Answer) throws -> JSONValue)?
    private let placeAsset: (@Sendable (NativeActionWorkspace.Asset) throws -> JSONValue)?
    private let onFinish: @MainActor (Result<Data?, Error>) -> Void
    private var window: NSWindow?
    private var embeddedView: EditorPanelDock?
    private var webView: WKWebView?
    private var remoteWebViews: PanelRemoteWebViews?
    private var loadedNavigation: WKNavigation?
    private var desiredVisibility: Bool
    private var selectedPanelID: String
    private var panelPicker: NSPopUpButton?
    private let panelMenuButton = NSButton()
    private var standaloneHeaderHeight: NSLayoutConstraint?
    private var panelMenuOpening = false
    private var deliveredVisibility: Bool?
    private var deliveredPanelID: String?
    private var visibilityInFlight = false
    private var menuAvailabilityDuringShow: Bool?
    private var networkTasks: [UUID: Task<Void, Never>] = [:]
    private var previewTasks: [PanelPreviewCache.Key: (id: UUID, task: Task<NetworkReply, Error>)] = [:]
    private var localPreviewTasks: [UUID: Task<Void, Never>] = [:]
    private var largeNetworkRequests = 0
    private var byteTransfers: [String: Data] = [:]
    private var storageUploads: [String: PanelStorageUpload] = [:]
    private var temporaryFolder: URL?
    private var subjectMaskWork: Task<Data, Error>?
    private var subjectMaskWaiters = 0
    private var commitBuffer: Data?
    private var actionWorkspace: NativeActionWorkspace?
    /// The panel operation that began the current (or last) workspace. A request from an operation
    /// that already ended is answered without touching the current one.
    private var actionOwner: Int64?
    /// The failure that ended the current operation's workspace. Later requests of that operation
    /// report it instead of a closed workspace, and show no further notice.
    private var actionFailure: String?
    private var actionNotice = PanelActionNoticeState()
    /// The running operation shown next to the pointer while it is over the window the panel works in.
    private var busyActivity = PanelBusyActivity()
    private var busyPointer: PanelBusyPointer?
    /// The color choice a panel's showColorPicker is waiting for, if any.
    private var colorPicker: PanelColorPicker?
    private var colorPickerEpoch = 0
    private var actionInFlight = false
    private var actionHasMutation = false
    private var pendingPlacement: NativeActionWorkspace.Asset?
    private var actionPixels: Data?
    private var pixelUpload: PixelUpload?
    private var applyInFlight = false
    /// A history synchronization holds the session's Apply lock off the main thread. No
    /// workspace may begin meanwhile, because reading the action source would wait for it.
    private var historySyncInFlight = false
    private var pendingFinish: Result<Data?, Error>?
    private var finished = false
    private var navigationPending = false

    init(panel: CCXPackage.Panel, image: UXPPixels, resolution: Double? = nil, document: UXPPanelHost.DocumentInfo? = nil,
         sourceContext: (label: String, help: String)? = nil, editorWindowNumber: Int? = nil,
         editableLayer: NativeActionWorkspace.EditableLayer? = nil, editorDestinationKey: String? = nil,
         supportsEditable: Bool = false, usesComposite: Bool = false,
         actionSource: (@Sendable () -> NativeActionWorkspace.Source)? = nil,
         synchronizeHistory: (@Sendable () throws -> PhotoCraftBridge.LayerSession.HistorySync)? = nil,
         apply: (@Sendable (Data) throws -> Void)? = nil,
         applyActionResult: (@Sendable (NativeActionWorkspace.Answer) throws -> JSONValue)? = nil,
         placeAsset: (@Sendable (NativeActionWorkspace.Asset) throws -> JSONValue)? = nil,
         onFinish: @escaping @MainActor (Result<Data?, Error>) -> Void) {
        self.panel = panel
        self.selectedPanelID = panel.entrypoints[0].id
        self.width = image.width
        self.height = image.height
        self.dpi = resolution ?? image.dpiWidth
        self.document = document
        self.sourceContext = sourceContext
        self.pixels = image.rgba
        self.editorWindowNumber = editorWindowNumber
        self.editableLayer = editableLayer
        self.editorDestinationKey = editorDestinationKey
        self.supportsEditable = supportsEditable
        self.usesComposite = usesComposite
        self.actionSource = actionSource
        self.synchronizeHistory = synchronizeHistory
        actionExecutable = actionSource.map { _ in Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/PhotoCraft") }
        self.apply = apply
        self.applyActionResult = applyActionResult
        self.placeAsset = placeAsset
        self.onFinish = onFinish
        desiredVisibility = editorWindowNumber == nil
    }

    func open() {
        let rules = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]"#
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "PluginCraftPanelNetworkV1", encodedContentRuleList: rules) { rules, error in
            Task { @MainActor in
                guard let rules else { self.end(.failure(error ?? PanelError("Panel network isolation could not initialize."))); return }
                do { try self.show(rules: rules) }
                catch { self.end(.failure(error)) }
            }
        }
    }

    private func show(rules: WKContentRuleList) throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(PanelAssets(panel: panel), forURLScheme: Self.scheme)
        let controller = configuration.userContentController
        controller.add(rules)
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "pluginCraft")

        struct Configuration: Encodable {
            let width: Int
            let height: Int
            let dpi: Double
            let layerName: String
            let documentName: String?
            let zoom: Double?
            let pluginID: String
            let pluginName: String
            let pluginVersion: String
            let manifestVersion: Int
            let panels: [CCXPackage.Entrypoint]
            let assets: [String]
            let modules: [String: String]
            let webStorage: [[String]]
            let permissions: [String: JSONValue]
            let persistentApply: Bool
            let nativeActions: Bool
            let directPlacement: Bool
            let editorShortcuts: Bool
            let editableLayer: NativeActionWorkspace.EditableLayer?
            let editorDestinationKey: String?
            let editorHistorySync: Bool
            let assetDownloadURL: String?
        }
        let paths = panel.assetPaths
        let config = Configuration(width: width, height: height, dpi: dpi, layerName: document?.layerName ?? "PhotoCraft layer",
                                   documentName: document?.name, zoom: document?.zoom, pluginID: panel.id,
                                   pluginName: panel.name, pluginVersion: panel.version,
                                   manifestVersion: panel.manifestVersion, panels: panel.entrypoints,
                                   assets: paths, modules: localModules(paths), webStorage: (try? readWebStorage()) ?? [],
                                   permissions: panel.permissions, persistentApply: apply != nil,
                                   nativeActions: actionExecutable != nil, directPlacement: placeAsset != nil,
                                   editorShortcuts: editorWindowNumber != nil, editableLayer: editableLayer,
                                   editorDestinationKey: editorDestinationKey,
                                   editorHistorySync: synchronizeHistory != nil && actionExecutable != nil,
                                   assetDownloadURL: PanelNetworkPolicy.assetDownloadURL(packageID: panel.id))
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        controller.addUserScript(WKUserScript(source: "globalThis.pluginCraftConfig = \(json);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        var resources = ["presentation", "bootstrap", "color-picker", "photoshop", "uxp", "remote-webview", "catalog-download"]
        // This package expects the UXP host to register these widgets. Other panels
        // may register their own Spectrum Web Components after navigation starts.
        if panel.id == "df770c28" {
            resources += ["spectrum-textfield", "spectrum-controls"]
        }
        for resource in resources {
            guard let path = Bundle.main.url(forResource: resource, withExtension: "js", subdirectory: "PanelRuntime") else {
                throw PanelError("The UXP panel runtime is missing. Rebuild PluginCraft.")
            }
            let source = try String(contentsOf: path, encoding: .utf8)
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.underPageBackgroundColor = .windowBackgroundColor
        webView.navigationDelegate = self
        self.webView = webView
        remoteWebViews = PanelRemoteWebViews(parent: webView, packageID: panel.id, permissions: panel.permissions)
        var location = URLComponents()
        location.scheme = Self.scheme
        location.host = "panel"
        location.path = "/" + panel.main
        guard let url = location.url else { throw PanelError("The CCX has an invalid panel URL.") }
        panelMenuButton.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        panelMenuButton.bezelStyle = .recessed
        panelMenuButton.controlSize = .small
        panelMenuButton.setAccessibilityLabel("Panel menu")
        panelMenuButton.toolTip = "Panel menu"
        panelMenuButton.target = self
        panelMenuButton.action = #selector(openPanelMenu(_:))
        panelMenuButton.isHidden = true
        if panel.entrypoints.count > 1 {
            let picker = NSPopUpButton(frame: .zero, pullsDown: false)
            picker.controlSize = .small
            picker.lineBreakMode = .byTruncatingTail
            picker.setAccessibilityLabel("Panel entrypoint")
            picker.toolTip = sourceContext?.help
            for entry in panel.entrypoints {
                let title = sourceContext.map { "\(entry.label) — \($0.label)" } ?? entry.label
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = entry.id
                picker.menu?.addItem(item)
            }
            picker.selectItem(at: 0)
            picker.target = self
            picker.action = #selector(panelPicked(_:))
            panelPicker = picker
        }
        if let editorWindowNumber {
            guard let editor = NSApp.window(withWindowNumber: editorWindowNumber), let content = editor.contentView else {
                throw PanelError("The PhotoCraft editor window is no longer open.")
            }
            try embed(webView, url: url, in: content, editor: editor)
        } else {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_120, height: 760),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "\(panel.name) — PluginCraft"
            window.minSize = NSSize(width: 360, height: 440)
            guard let content = window.contentView else { throw PanelError("The UXP panel window has no content view.") }
            installStandalonePanel(webView, in: content)
            window.delegate = self
            window.isReleasedWhenClosed = false
            self.window = window
            busyPointer = PanelBusyPointer(host: window, announcement: "\(panel.name) is processing")
            window.center()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            webView.load(URLRequest(url: url))
        }
    }

    private func localModules(_ paths: [String]) -> [String: String] {
        // CommonJS require is synchronous. Make bounded package sources available before the
        // page loads, while letting ordinary HTML script tags load large assets as before.
        var bytesRemaining = 16 * 1_024 * 1_024
        var modules: [String: String] = [:]
        for path in paths where path.hasSuffix(".js") || path.hasSuffix(".json") {
            guard let data = panel.assets[path], data.count <= bytesRemaining,
                  let source = String(data: data, encoding: .utf8) else { continue }
            modules[path] = source
            bytesRemaining -= data.count
        }
        return modules
    }

    private func installStandalonePanel(_ webView: WKWebView, in content: NSView) {
        let header = NSStackView(views: [panelPicker ?? NSView(), panelMenuButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        let headerHeight = header.heightAnchor.constraint(equalToConstant: panelPicker == nil ? 0 : 34)
        standaloneHeaderHeight = headerHeight
        for view in [header, webView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            headerHeight,
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            header.topAnchor.constraint(equalTo: content.topAnchor),
            webView.topAnchor.constraint(equalTo: header.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
    }

    private func embed(_ webView: WKWebView, url: URL, in content: NSView, editor: NSWindow) throws {
        // The dock gives the editor's view ⌘Z and ⇧⌘Z itself, so no menu notification follows them, and a
        // click on the editor's own History panel sends no menu action either.
        let dock = try EditorPanelDock(webView: webView, title: panel.name, panelPicker: panelPicker, panelMenuButton: panelMenuButton,
                                       sourceContext: sourceContext,
                                       onHistoryShortcut: { [weak self] in self?.notifyEditorHistoryChanged() },
                                       onEditorClick: synchronizeHistory == nil ? nil : { [weak self] in
            self?.notifyEditorHistoryChanged()
        },
                                       onFirstLayout: { [weak editor, weak webView] in
            NSApp.activate(ignoringOtherApps: true)
            editor?.makeKeyAndOrderFront(nil)
            webView?.load(URLRequest(url: url))
        }, onVisibilityChange: { [weak self] visible in
            if !visible { self?.cancelColorPicker() }
            self?.desiredVisibility = visible
            self?.syncPanelVisibility()
        }) { [weak self] in
            self?.end(.success(nil))
        }
        dock.attach(to: content)
        embeddedView = dock
        busyPointer = PanelBusyPointer(host: editor, announcement: "\(panel.name) is processing")
        NotificationCenter.default.addObserver(self, selector: #selector(editorWillClose),
                                               name: NSWindow.willCloseNotification, object: editor)
        if synchronizeHistory != nil {
            // Menu Undo, Redo and history commands, chosen with the mouse or their shortcuts.
            NotificationCenter.default.addObserver(self, selector: #selector(editorMenuAction),
                                                   name: NSMenu.didSendActionNotification, object: nil)
        }
    }

    @objc private func editorMenuAction(_ notification: Notification) {
        notifyEditorHistoryChanged()
    }

    /// Asks the panel to check the editor's history once its current operation, if any, ends.
    /// The panel throttles these checks and runs them in its operation order.
    private func notifyEditorHistoryChanged() {
        guard synchronizeHistory != nil, !finished, loadedNavigation != nil else { return }
        webView?.callAsyncJavaScript("globalThis.pluginCraftEditorHistoryChanged?.()", arguments: [:],
                                     in: nil, in: .page, completionHandler: nil)
    }

    @objc private func panelPicked(_ sender: NSPopUpButton) {
        if let id = sender.selectedItem?.representedObject as? String { selectPanel(id) }
    }

    private func selectPanel(_ id: String) {
        selectedPanelID = id
        if let panelPicker { panelPicker.selectItem(at: panelPicker.indexOfItem(withRepresentedObject: id)) }
        syncPanelVisibility()
    }

    private var menuPanelID: String? {
        guard !finished, !visibilityInFlight, desiredVisibility, deliveredVisibility == true,
              deliveredPanelID == selectedPanelID, loadedNavigation != nil else { return nil }
        return selectedPanelID
    }

    private func setPanelMenuAvailable(_ available: Bool) {
        if let embeddedView {
            embeddedView.setPanelMenuAvailable(available)
        } else {
            panelMenuButton.isHidden = !available
            standaloneHeaderHeight?.constant = panelPicker != nil || available ? 34 : 0
        }
    }

    @objc private func openPanelMenu(_ sender: NSButton) {
        guard !panelMenuOpening, let id = menuPanelID, let navigation = loadedNavigation, let webView else { return }
        panelMenuOpening = true
        webView.callAsyncJavaScript("return globalThis.pluginCraftPanelMenu(id)", arguments: ["id": id], in: nil, in: .page) { [weak self, weak sender] result in
            guard let self else { return }
            defer { self.panelMenuOpening = false }
            guard let sender, sender.window != nil, self.menuPanelID == id, self.loadedNavigation === navigation,
                  case .success(let encoded) = result else { return }
            let items = PanelMenuItem.decode(encoded)
            guard !items.isEmpty else {
                self.setPanelMenuAvailable(false)
                return
            }
            let menu = self.makePanelMenu(items, panelID: id, navigation: navigation)
            let location = NSPoint(x: sender.bounds.maxX - menu.size.width, y: sender.bounds.minY - 2)
            menu.popUp(positioning: nil, at: location, in: sender)
        }
    }

    private func makePanelMenu(_ items: [PanelMenuItem], panelID: String, navigation: WKNavigation) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for item in items {
            if item.id == "-" {
                menu.addItem(.separator())
                continue
            }
            let action = item.children.isEmpty ? #selector(invokePanelMenu(_:)) : nil
            let entry = NSMenuItem(title: item.title, action: action, keyEquivalent: "")
            entry.target = self
            entry.isEnabled = item.enabled
            entry.state = item.checked ? .on : .off
            entry.representedObject = PanelMenuSelection(panelID: panelID, itemID: item.id, navigation: navigation)
            if !item.children.isEmpty { entry.submenu = makePanelMenu(item.children, panelID: panelID, navigation: navigation) }
            menu.addItem(entry)
        }
        return menu
    }

    @objc private func invokePanelMenu(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? PanelMenuSelection, menuPanelID == selection.panelID,
              loadedNavigation === selection.navigation, let webView else { return }
        let arguments = ["panelID": selection.panelID, "itemID": selection.itemID]
        webView.callAsyncJavaScript("return await globalThis.pluginCraftInvokePanelMenu(panelID, itemID)",
                                    arguments: arguments, in: nil, in: .page) { [weak self] result in
            guard let self, self.menuPanelID == selection.panelID, self.loadedNavigation === selection.navigation,
                  case .failure(let error) = result, let window = self.panelMenuButton.window,
                  window.attachedSheet == nil else { return }
            NSAlert(error: error).beginSheetModal(for: window)
        }
    }

    @objc private func editorWillClose() { end(.success(nil)) }

    func windowWillClose(_ notification: Notification) { end(.success(nil), close: false) }

    func windowDidMiniaturize(_ notification: Notification) {
        desiredVisibility = false
        syncPanelVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        desiredVisibility = true
        syncPanelVisibility()
    }

    private func end(_ outcome: Result<Data?, Error>, close: Bool = true) {
        guard !finished else { return }
        finished = true
        busyPointer?.stop()
        busyPointer = nil
        cancelColorPicker()
        colorPicker = nil
        NotificationCenter.default.removeObserver(self)
        if let webView, loadedNavigation != nil {
            // Give teardown hooks a chance to run without waiting for plugin callbacks on close.
            webView.evaluateJavaScript("void globalThis.pluginCraftDestroyPanels()", completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { withExtendedLifetime(webView) {} }
        }
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "pluginCraft", contentWorld: .page)
        remoteWebViews?.reset()
        remoteWebViews = nil
        embeddedView?.detach()
        embeddedView = nil
        if close { window?.close() }
        webView = nil
        window = nil
        subjectMaskWork?.cancel()
        subjectMaskWork = nil
        cancelNetworkTasks()
        if let temporaryFolder { try? FileManager.default.removeItem(at: temporaryFolder) }
        temporaryFolder = nil
        commitBuffer = nil
        clearActionWorkspace()
        if applyInFlight {
            // The dock can disappear immediately while its current transaction retains the session.
            pendingFinish = outcome
        } else {
            onFinish(outcome)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame != nil, action.request.url?.scheme == Self.scheme,
              action.request.url?.host == "panel" else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        end(.failure(error))
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationPending = true
        cancelColorPicker()
        remoteWebViews?.reset()
        clearActionWorkspace()
        actionNotice = PanelActionNoticeState()
        busyActivity.reset()
        updateBusyPointer()
        loadedNavigation = nil
        deliveredVisibility = nil
        visibilityInFlight = false
        setPanelMenuAvailable(false)
        cancelNetworkTasks()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // The old page can send notices during provisional loading. New-page owners restart at 1.
        actionNotice = PanelActionNoticeState()
        busyActivity.reset()
        navigationPending = false
        updateBusyPointer()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loadedNavigation = navigation
        syncPanelVisibility()
    }

    private func syncPanelVisibility() {
        remoteWebViews?.setVisible(desiredVisibility)
        guard !finished, !visibilityInFlight, (deliveredVisibility != desiredVisibility || deliveredPanelID != selectedPanelID),
              let navigation = loadedNavigation, let webView else { return }
        visibilityInFlight = true
        menuAvailabilityDuringShow = nil
        setPanelMenuAvailable(false)
        let visible = desiredVisibility
        let id = selectedPanelID
        let script = """
            if (!visible) { await globalThis.pluginCraftHidePanel(); return '[]'; }
            await globalThis.pluginCraftShowPanel(id);
            return globalThis.pluginCraftPanelMenu(id);
            """
        webView.callAsyncJavaScript(script, arguments: ["visible": visible, "id": id], in: nil, in: .page) { [weak self] result in
            guard let self, !self.finished, self.loadedNavigation === navigation else { return }
            self.visibilityInFlight = false
            switch result {
            case .success(let encoded):
                self.deliveredPanelID = id
                self.deliveredVisibility = visible
                let hasMenu = self.menuAvailabilityDuringShow ?? !PanelMenuItem.decode(encoded).isEmpty
                self.setPanelMenuAvailable(self.menuPanelID == id && hasMenu)
                self.syncPanelVisibility()
            case .failure(let error):
                self.end(.failure(error))
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        end(.failure(PanelError("The UXP panel process stopped.")))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard !finished, message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == Self.scheme,
              message.frameInfo.request.url?.host == "panel", let body = message.body as? [String: Any],
              let operation = body["operation"] as? String, let parameters = body["params"] as? [String: Any] else {
            replyHandler(nil, "Invalid panel request.")
            return
        }
        if operation == "network" {
            requestNetwork(parameters, replyHandler: replyHandler)
            return
        }
        if operation == "storagePreview" {
            readStoragePreview(parameters, replyHandler: replyHandler)
            return
        }
        if operation == "finishCommit" {
            finishCommit(replyHandler)
            return
        }
        if operation == "subjectMask" {
            readSubjectMask(parameters, replyHandler: replyHandler)
            return
        }
        if operation == "actionWorkspace" {
            handleActionWorkspace(parameters, replyHandler: replyHandler)
            return
        }
        if operation == "editorHistorySync" {
            synchronizeEditorHistory(replyHandler)
            return
        }
        if operation == PanelColorPickerRequest.operation {
            chooseColor(parameters, replyHandler: replyHandler)
            return
        }
        do {
            let answer = try handle(operation, parameters: parameters)
            replyHandler(answer, nil)
        } catch { replyHandler(nil, error.localizedDescription) }
    }

    /// Shows the color chooser for a panel's showColorPicker on the window that hosts the panel and
    /// replies once: chosen, or cancelled (Cancel, Escape, hiding or closing the panel, navigation,
    /// or the host window closing). It changes no document, history or editor color, and hides the
    /// busy pointer while the user chooses.
    private func chooseColor(_ parameters: [String: Any], replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        let request: PanelColorPickerRequest
        do { request = try PanelColorPickerRequest(parameters) }
        catch { replyHandler(nil, error.localizedDescription); return }
        guard let host = embeddedView?.window ?? window, desiredVisibility else {
            replyHandler(PanelColorPickerOutcome.cancelled.reply(id: request.id), nil)
            return
        }
        let picker = colorPicker ?? PanelColorPicker()
        colorPicker = picker
        let epoch = colorPickerEpoch
        let suspension = suspendBusyPointer()
        Task { @MainActor in
            // Closing, hiding or navigating may happen before this task gets its first turn.
            guard !finished, desiredVisibility, colorPicker === picker, colorPickerEpoch == epoch,
                  host.isVisible else {
                suspension?.end()
                replyHandler(PanelColorPickerOutcome.cancelled.reply(id: request.id), nil)
                return
            }
            let result = await picker.choose(request, attachedTo: host, title: panel.name)
            suspension?.end()
            switch result {
            case .success(let outcome): replyHandler(outcome.reply(id: request.id), nil)
            case .failure(let error): replyHandler(nil, error.localizedDescription)
            }
        }
    }

    private func cancelColorPicker() {
        colorPickerEpoch += 1
        colorPicker?.cancel()
    }

    /// Reports whether the editor's document returned to a version this session delivered, and
    /// adopts that version for the next Apply. It never waits on PhotoCraft on the main thread.
    private func synchronizeEditorHistory(_ replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let synchronizeHistory else {
            replyHandler(["state": "unchanged"], nil)
            return
        }
        guard !applyInFlight, !actionInFlight, actionWorkspace == nil, commitBuffer == nil, pendingPlacement == nil,
              !historySyncInFlight else {
            replyHandler(["state": "busy"], nil)
            return
        }
        historySyncInFlight = true
        updateBusyPointer()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result { try synchronizeHistory() }
            DispatchQueue.main.async {
                self.historySyncInFlight = false
                self.updateBusyPointer()
                guard !self.finished else {
                    replyHandler(nil, "The panel was closed.")
                    return
                }
                do {
                    switch try outcome.get() {
                    case .unchanged: replyHandler(["state": "unchanged"], nil)
                    case .pending: replyHandler(["state": "pending"], nil)
                    case .stale: replyHandler(["state": "stale"], nil)
                    case .busy: replyHandler(["state": "busy"], nil)
                    case .reset: replyHandler(["state": "reset"], nil)
                    case .restored(let effect, let key):
                        let metadata = try JSONSerialization.jsonObject(with: JSONEncoder().encode(effect.layer))
                        // The panel reads the restored root's appearance from the worker's state, as
                        // it does after its own Apply.
                        var reply: [String: Any] = ["state": "restored", "editableLayer": metadata, "editorDestinationKey": key]
                        reply["editableLayerState"] = effect.state
                        replyHandler(reply, nil)
                    }
                } catch {
                    replyHandler(nil, error.localizedDescription)
                }
            }
        }
    }

    private func readSubjectMask(_ parameters: [String: Any],
                                 replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        do {
            let range = try chunkRange(width * height, parameters)
            guard subjectMaskWaiters < 8 else { throw PanelError("Too many pending subject mask requests.") }
            let work = subjectMaskWork ?? Task.detached(priority: .userInitiated) { [pixels, width, height] in
                try ForegroundSubjectMask.make(pixels: pixels, width: width, height: height)
            }
            subjectMaskWork = work
            subjectMaskWaiters += 1
            Task { @MainActor [weak self] in
                let outcome = await work.result
                guard let self, !self.finished else {
                    replyHandler(nil, "The panel was closed.")
                    return
                }
                self.subjectMaskWaiters -= 1
                switch outcome {
                case .success(let mask):
                    replyHandler(["size": mask.count, "base64": mask[range].base64EncodedString()], nil)
                case .failure(let error):
                    replyHandler(nil, error.localizedDescription)
                }
            }
        } catch { replyHandler(nil, error.localizedDescription) }
    }

    private func finishCommit(_ replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let rgba = commitBuffer, rgba.count == pixels.count else {
            commitBuffer = nil
            showActionFailure("Apply returned an incomplete image.")
            replyHandler(nil, "Apply returned an incomplete image.")
            return
        }
        commitBuffer = nil
        deliver(rgba, replyHandler: replyHandler)
    }

    private func deliver(_ rgba: Data, replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let apply else {
            replyHandler(true, nil)
            end(.success(rgba))
            return
        }
        deliverToEditor({
            try apply(rgba)
            return .boolean(true)
        }, replyHandler: replyHandler)
    }

    /// Every failure to update the editor shows its reason in the panel, because a plug-in may
    /// ignore the rejected promise. The panel keeps its settings, so Apply can be retried.
    private func deliverToEditor(_ delivery: @escaping @Sendable () throws -> JSONValue, failureTitle: String? = nil,
                                 replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        applyInFlight = true
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result { try delivery() }
            DispatchQueue.main.async {
                self.applyInFlight = false
                switch outcome {
                case .success(let value):
                    do {
                        self.clearActionFailure()
                        replyHandler(try Self.bridgeValue(value), nil)
                        if case .object(let result) = value, case .boolean(true) = result["releasedLayers"] {
                            // The capture belongs to the former Smart Object. A new panel
                            // opening will capture the newly selected artwork.
                            DispatchQueue.main.async { self.end(.success(nil)) }
                        }
                    }
                    catch { replyHandler(nil, error.localizedDescription) }
                case .failure(let error):
                    if !self.finished { self.showActionFailure(error.localizedDescription, title: failureTitle) }
                    replyHandler(nil, error.localizedDescription)
                }
                if let finish = self.pendingFinish {
                    self.pendingFinish = nil
                    self.onFinish(finish)
                }
            }
        }
    }

    private struct PixelUpload {
        let options: JSONValue
        let count: Int
        var bytes: Data
    }

    private func clearActionWorkspace() {
        actionWorkspace = nil
        actionHasMutation = false
        pendingPlacement = nil
        actionPixels = nil
        pixelUpload = nil
    }

    private func actionFields(_ input: Any?) throws -> [String: JSONValue] {
        guard let object = input as? [String: Any], JSONSerialization.isValidJSONObject(object) else {
            throw PanelError("The Photoshop action options are invalid.")
        }
        let encoded = try JSONSerialization.data(withJSONObject: object)
        guard encoded.count <= 64 * 1_024 else { throw PanelError("The Photoshop action options are too large.") }
        return try JSONDecoder().decode([String: JSONValue].self, from: encoded)
    }

    private func handleActionWorkspace(_ parameters: [String: Any],
                                       replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        let owner = (parameters["transaction"] as? NSNumber).map { $0.int64Value }
        let placementTitle = "\(panel.name) could not place the asset"
        let isPlacement = parameters["assetFile"] != nil || parameters["command"] as? String == "finish" && pendingPlacement != nil
        let startsOperation = ["begin", "stagePlacement"].contains(parameters["command"] as? String ?? "")
        if let owner, let actionOwner, owner != actionOwner, !startsOperation {
            // A late request or abort of an operation that already ended: the current one stays.
            if parameters["command"] as? String == "abort" {
                replyHandler(true, nil)
            } else {
                replyHandler(nil, "This Photoshop operation has already ended.")
            }
            return
        }
        do {
            guard let actionSource, let executable = actionExecutable,
                  let command = parameters["command"] as? String, !actionInFlight, !applyInFlight,
                  !historySyncInFlight, commitBuffer == nil else {
                throw PanelError("The Photoshop action workspace is unavailable or busy.")
            }
            if command == "abort" {
                clearActionWorkspace()
                replyHandler(true, nil)
                return
            }
            if command == "stagePlacement" {
                guard placeAsset != nil, owner != nil, actionWorkspace == nil, pendingPlacement == nil else {
                    throw PanelError("Place a downloaded asset in its own Photoshop operation.")
                }
                clearActionFailure()
                let descriptor = try actionFields(parameters["descriptor"])
                try validateDownloadedPlacement(descriptor)
                let asset = try placementAsset(parameters)
                guard !asset.immutable else { throw PanelError("Use a saved or temporary file for direct placement.") }
                pendingPlacement = asset
                actionOwner = owner
                actionFailure = nil
                replyHandler(true, nil)
                return
            }
            if command == "finish", let staged = pendingPlacement, let placeAsset {
                guard parameters["releaseLayers"] as? Bool != true, pixelUpload == nil else {
                    throw PanelError("Place a downloaded asset in its own Photoshop operation.")
                }
                clearActionWorkspace()
                deliverToEditor({ try placeAsset(staged) }, failureTitle: placementTitle, replyHandler: replyHandler)
                return
            }
            let workspace: NativeActionWorkspace
            var fields: [String: JSONValue] = [:]
            var asset: NativeActionWorkspace.Asset?
            var upload: Data?
            var workerCommand = command
            if command == "begin" {
                guard actionWorkspace == nil, pendingPlacement == nil, height <= NativeActionWorkspace.maxPixels / width else {
                    throw PanelError("The Photoshop action workspace needs a canvas of at most \(NativeActionWorkspace.maxPixels.formatted()) pixels.")
                }
                let source = actionSource()
                workspace = try NativeActionWorkspace(executable: executable, source: source)
                actionWorkspace = workspace
                actionOwner = owner
                actionFailure = nil
                fields["documentName"] = document.map { .string($0.name) }
                if source.layerIndex == nil {
                    fields["sourceName"] = document.map { .string($0.layerName) }
                }
                fields["zoom"] = document?.zoom.map { .number($0) }
                fields["dpi"] = .number(dpi)
            } else {
                guard let current = actionWorkspace else {
                    if let actionFailure {
                        // The plug-in continued after its failed step: keep the first cause on
                        // screen and in the reply rather than a closed-workspace notice.
                        replyHandler(nil, actionFailure)
                        return
                    }
                    throw PanelError("The Photoshop action workspace has closed.")
                }
                workspace = current
            }
            switch command {
            case "begin", "finish":
                guard pixelUpload == nil else { throw PanelError("There is an incomplete Photoshop pixel write.") }
                if command == "finish" {
                    if usesComposite {
                        // Deliver rendered pixels but retain the virtual Smart Object source so
                        // the next Apply sees the same layer kind and settings as this one.
                        fields["renderOnly"] = .boolean(true)
                        fields["retainEditableSource"] = .boolean(true)
                    } else {
                        fields["preferLayeredResult"] = .boolean(supportsEditable)
                        if parameters["releaseLayers"] as? Bool == true {
                            fields["releaseLayers"] = .boolean(true)
                        }
                    }
                } else {
                    // A new operation replaces the notice from an earlier failure.
                    clearActionFailure()
                }
            case "step":
                guard pixelUpload == nil else { throw PanelError("There is an incomplete Photoshop pixel write.") }
                let descriptor = try actionFields(parameters["descriptor"])
                fields["descriptor"] = .object(descriptor)
                guard case .string(let action) = descriptor["_obj"] else {
                    throw PanelError("The Photoshop action name is missing.")
                }
                if pendingPlacement != nil, action != "get" {
                    throw PanelError("Place a downloaded asset in its own Photoshop operation.")
                }
                if action == "placeEvent" {
                    asset = try placementAsset(parameters)
                    if let asset, !asset.immutable {
                        guard placeAsset != nil, !actionHasMutation else {
                            throw PanelError("Place a downloaded asset in its own Photoshop operation.")
                        }
                        try validateDownloadedPlacement(descriptor)
                        pendingPlacement = asset
                        actionHasMutation = true
                        replyHandler(["result": [:] as [String: Any]], nil)
                        return
                    }
                }
                if action != "get" {
                    actionHasMutation = true
                }
            case "readPixels":
                guard pixelUpload == nil else { throw PanelError("There is an incomplete Photoshop pixel write.") }
                fields["options"] = .object(try actionFields(parameters["options"]))
            case "beginPutPixels":
                guard pendingPlacement == nil else {
                    throw PanelError("Place a downloaded asset in its own Photoshop operation.")
                }
                let options = try actionFields(parameters["options"])
                let limit = Int64(NativeActionWorkspace.maxPixels)
                guard pixelUpload == nil, case .integer(let width) = options["width"], (1...limit).contains(width),
                      case .integer(let height) = options["height"], (1...(limit / width)).contains(height),
                      case .integer(let components) = options["components"], components == 3 || components == 4 else {
                    throw PanelError("The Photoshop pixel write has invalid dimensions.")
                }
                let count = Int(width * height * components)
                pixelUpload = PixelUpload(options: .object(options), count: count, bytes: Data(capacity: count))
                replyHandler(true, nil)
                return
            case "finishPutPixels":
                guard let staged = pixelUpload, staged.bytes.count == staged.count else {
                    throw PanelError("The Photoshop pixel write is incomplete.")
                }
                pixelUpload = nil
                actionHasMutation = true
                fields["options"] = staged.options
                workerCommand = "writePixels"
                upload = staged.bytes
            case "checkpoint", "restoreCheckpoint", "releaseCheckpoint":
                // Pixel uploads must be complete. A pending placement cannot be captured or
                // restored by the worker, but releasing an old checkpoint is safe when committing it.
                guard pixelUpload == nil else { throw PanelError("There is an incomplete Photoshop pixel write.") }
                guard command == "releaseCheckpoint" || pendingPlacement == nil else {
                    throw PanelError("Place a downloaded asset in its own Photoshop operation.")
                }
                guard let number = parameters["checkpointID"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      case let value = number.doubleValue, value.isFinite, value.rounded(.towardZero) == value,
                      (1...9_007_199_254_740_991).contains(value) else {
                    throw PanelError("The Photoshop history checkpoint ID is invalid.")
                }
                fields["checkpointID"] = .integer(Int64(value))
            default:
                throw PanelError("The Photoshop action workspace operation is unsupported.")
            }
            actionPixels = nil
            actionInFlight = true
            let work = (fields, workerCommand, asset, upload)
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = Result { try workspace.perform(work.0, command: work.1, asset: work.2, upload: work.3) }
                DispatchQueue.main.async {
                    self.actionInFlight = false
                    guard !self.finished, self.actionWorkspace === workspace else {
                        replyHandler(nil, "The Photoshop action workspace has closed.")
                        return
                    }
                    switch outcome {
                    case .failure(let error as NativeActionWorkspace.RecoverableFailure):
                        // A failed read left the worker's documents unchanged; the plug-in decides.
                        replyHandler(nil, error.localizedDescription)
                    case .failure(let error):
                        self.clearActionWorkspace()
                        self.actionFailure = error.localizedDescription
                        self.showActionFailure(error.localizedDescription)
                        replyHandler(nil, error.localizedDescription)
                    case .success(let answer):
                        do {
                            switch command {
                            case "finish":
                                self.clearActionWorkspace()
                                guard let applyActionResult = self.applyActionResult else {
                                    throw PanelError("The Photoshop action returned no image.")
                                }
                                self.deliverToEditor({
                                    try withExtendedLifetime(workspace) { try applyActionResult(answer) }
                                }, replyHandler: replyHandler)
                            case "readPixels":
                                self.actionPixels = answer.pixels
                                replyHandler(answer.result?.value ?? NSNull(), nil)
                            default:
                                // These are the worker's parsed reply objects, already valid for WebKit.
                                var response: [String: Any] = [:]
                                response["result"] = answer.result?.value
                                response["state"] = answer.result?.state
                                if command == "begin" {
                                    // Both this host and the worker must support all three
                                    // checkpoint commands; an older host never sets this flag.
                                    response["historyCheckpoints"] =
                                        (answer.result?.value as? [String: Any])?["historyCheckpoints"] as? Bool == true
                                }
                                replyHandler(response, nil)
                            }
                        } catch {
                            self.clearActionWorkspace()
                            self.actionFailure = error.localizedDescription
                            self.showActionFailure(error.localizedDescription)
                            replyHandler(nil, error.localizedDescription)
                        }
                    }
                }
            }
        } catch {
            showActionFailure(error.localizedDescription, title: isPlacement ? placementTitle : nil)
            replyHandler(nil, error.localizedDescription)
        }
    }

    private static func bridgeValue(_ value: JSONValue) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
    }

    private func showActionFailure(_ message: String, title: String? = nil) {
        // Stop the current busy feedback before the SDK observes this native failure.
        busyActivity.nativeFailure()
        updateBusyPointer()
        let message = actionNotice.nativeFailure(String(message.prefix(480)))
        webView?.callAsyncJavaScript("globalThis.pluginCraftShowActionError(title, message)",
            arguments: ["title": title ?? "\(panel.name) could not finish Apply", "message": message],
            in: nil, in: .page, completionHandler: nil)
    }

    private func updateBusyPointer() {
        busyPointer?.setBusy(!finished && (busyActivity.running || historySyncInFlight))
    }

    /// Hides the busy spinner while the host waits for the user, such as a picker or dialog the panel
    /// opened during its operation (sheets and modal windows hide it already). End the token when the
    /// wait ends; ending it again, or after the panel closed, does nothing.
    private func suspendBusyPointer() -> PanelBusyPointer.Suspension? {
        busyPointer?.suspend()
    }

    private func clearActionFailure() {
        webView?.callAsyncJavaScript("globalThis.pluginCraftClearActionError?.()", arguments: [:],
                                     in: nil, in: .page, completionHandler: nil)
    }

    private func workspacePixels(_ p: [String: Any]) throws -> Any {
        guard actionWorkspace != nil, !actionInFlight else { throw PanelError("The Photoshop pixel transfer is unavailable.") }
        if p["kind"] as? String == "read", let actionPixels { return try chunk(actionPixels, p) }
        guard p["kind"] as? String == "write", let offset = p["offset"] as? Int, offset == pixelUpload?.bytes.count,
              let encoded = p["base64"] as? String, encoded.utf8.count <= 4 * (Self.chunkLimit + 2) / 3,
              let bytes = Data(base64Encoded: encoded), let staged = pixelUpload, !bytes.isEmpty,
              bytes.count <= min(Self.chunkLimit, staged.count - offset) else {
            throw PanelError("Invalid Photoshop pixel chunk.")
        }
        pixelUpload?.bytes.append(bytes)
        return true
    }

    private func handle(_ operation: String, parameters p: [String: Any]) throws -> Any {
        switch operation {
        case "editorHistory":
            guard let redo = p["redo"] as? Bool, let editorWindowNumber,
                  NSApp.keyWindow?.windowNumber == editorWindowNumber, desiredVisibility,
                  !applyInFlight, !actionInFlight, actionWorkspace == nil, commitBuffer == nil else { return false }
            // Docked, the editor's own view takes the key, and the dock reports it for the history check.
            if let embeddedView { return embeddedView.performHistoryShortcut(redo: redo) }
            guard let menu = NSApp.mainMenu else { return false }
            let invoked = Self.invokeHistoryShortcut(in: menu, redo: redo)
            // A direct send to the menu item's target posts no menu notification.
            if invoked { notifyEditorHistoryChanged() }
            return invoked
        case "remoteWebView": return try remoteWebViews?.handle(p) ?? false
        case "actionWorkspacePixels": return try workspacePixels(p)
        case "actionRuntime":
            guard !navigationPending else { return false }
            let update = try actionNotice.receive(p)
            // `receive` validated the owner and phase.
            if let owner = (p["transaction"] as? NSNumber)?.int64Value, let phase = p["phase"] as? String {
                busyActivity.receive(phase: phase, owner: owner)
                updateBusyPointer()
            }
            switch update {
            case .ignore: return false
            case .clear: clearActionFailure()
            case .show(let message): showActionFailure(message)
            case .status(let message):
                webView?.callAsyncJavaScript("globalThis.pluginCraftShowActionStatus(message)",
                    arguments: ["message": message], in: nil, in: .page, completionHandler: nil)
            }
            return true
        case "stackedPanelLayout":
            if panel.entrypoints.count > 1, let minimumWidth = panel.entrypoints.compactMap(\.minimumWidth).max() {
                embeddedView?.setMinimumContentWidth(minimumWidth)
            }
            return true
        case "unsupportedPhotoshopAction":
            let rawName = p["name"] as? String
            let name = rawName.flatMap { $0.range(of: #"^[A-Za-z][A-Za-z0-9]{0,63}$"#, options: .regularExpression) != nil ? $0 : nil }
            guard webView != nil else { return false }
            let message = switch name {
            case "newPlacedLayer": "This operation requires Photoshop Smart Object conversion."
            case let action?: "PluginCraft does not support the Photoshop action \(action) yet."
            case nil: "This operation requires a Photoshop action that PluginCraft does not support yet."
            }
            showActionFailure(message)
            return true
        case "panelMenuChanged":
            guard let id = p["panelID"] as? String, id == selectedPanelID, let available = p["hasMenu"] as? Bool else { return false }
            if visibilityInFlight { menuAvailabilityDuringShow = available }
            else if menuPanelID == id { setPanelMenuAvailable(available) }
            return true
        case "showPanel":
            guard case .object(let ipc) = panel.permissions["ipc"], case .boolean(true) = ipc["enablePluginCommunication"],
                  let id = p["id"] as? String, panel.entrypoints.contains(where: { $0.id == id }) else {
                throw PanelError("This panel cannot open the requested entrypoint.")
            }
            selectPanel(id)
            embeddedView?.expandForPanelRequest()
            window?.deminiaturize(nil)
            return true
        case "pixels": return try chunk(pixels, p)
        case "assetRead":
            guard let path = p["path"] as? String, let asset = try panel.asset(path) else { throw PanelError("Panel asset not found.") }
            return try chunk(asset, p)
        case "beginCommit":
            guard !applyInFlight, !actionInFlight, actionWorkspace == nil, commitBuffer == nil else {
                throw PanelError("An Apply operation is already in progress.")
            }
            clearActionFailure()
            commitBuffer = Data(capacity: pixels.count)
        case "commitChunk":
            guard let offset = p["offset"] as? Int, offset == commitBuffer?.count,
                  let encoded = p["base64"] as? String, encoded.utf8.count <= 4 * (Self.chunkLimit + 2) / 3,
                  let bytes = Data(base64Encoded: encoded), let count = commitBuffer?.count,
                  !bytes.isEmpty, bytes.count <= min(Self.chunkLimit, pixels.count - count) else {
                commitBuffer = nil
                throw PanelError("Invalid Apply pixel chunk.")
            }
            commitBuffer?.append(bytes)
        case "abortCommit":
            commitBuffer = nil
        case "webStorageUpdate":
            try updateWebStorage(p)
        case "storagePickFolder":
            return try pickPanelFolder()
        case "storageResolvePickedEntry":
            guard let address = p["url"] as? String, address.utf8.count <= 4_096 else {
                throw PanelError("Invalid panel file URL.")
            }
            let (grant, path) = try panelFolderGrants().resolve(fileURL: address)
            guard let kind = try panelDataEntryKind(["grant": grant.id, "path": path]) else { return NSNull() }
            return pickedFolderEntry(grant, path: path, kind: kind)
        case "storagePrepareHome":
            try createPanelDataFolder(["path": "Library"], allowExisting: true)
            try createPanelDataFolder(["path": "Library/Application Support"], allowExisting: true)
        case "storageCreateFolder":
            try createPanelDataFolder(p, allowExisting: false)
        case "storageList":
            return try listPanelDataEntries(p)
        case "storageEntry":
            return try panelDataEntryKind(p) as Any? ?? NSNull()
        case "storageBeginReadBytes":
            return try retainBytes(readStorageFile(p, limit: Self.binaryLimit))
        case "readByteTransfer":
            guard let id = p["id"] as? String, let data = byteTransfers[id] else {
                throw PanelError("The panel transfer has closed.")
            }
            return try chunk(data, p, limit: Self.fileChunkLimit)
        case "releaseByteTransfer":
            if let id = p["id"] as? String { byteTransfers[id] = nil }
        case "storageBeginWriteBytes":
            guard storageUploads.count < 4, let size = p["size"] as? Int, (0...Self.binaryLimit).contains(size),
                  let upload = try withPanelDataParent(p, { try PanelStorageUpload(directory: $0, destination: $1, size: size) }) else {
                throw PanelError("The panel could not start writing this file.")
            }
            let id = UUID().uuidString
            storageUploads[id] = upload
            return id
        case "storageWriteBytesChunk":
            guard let id = p["id"] as? String, let upload = storageUploads[id] else {
                throw PanelError("The panel file write has closed.")
            }
            do {
                guard let offset = p["offset"] as? Int, let base64 = p["base64"] as? String,
                      base64.utf8.count <= 4 * ((Self.fileChunkLimit + 2) / 3),
                      let data = Data(base64Encoded: base64), data.count <= Self.fileChunkLimit else {
                    throw PanelError("Invalid panel file chunk.")
                }
                try upload.append(data, at: offset)
            } catch {
                storageUploads[id] = nil
                throw error
            }
        case "storageFinishWriteBytes":
            guard let id = p["id"] as? String, let upload = storageUploads.removeValue(forKey: id) else {
                throw PanelError("The panel file write has closed.")
            }
            try upload.finish()
        case "storageAbortWriteBytes":
            if let id = p["id"] as? String { storageUploads[id] = nil }
        case "storageRead":
            let value: String? = try withPanelDataParent(p) { directory, name in
                let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else {
                    if errno == ENOENT { return nil }
                    throw PanelError("Panel data could not be read.")
                }
                let data = try readPanelData(fileDescriptor: fd, limit: Self.textLimit)
                guard let value = String(data: data, encoding: .utf8) else { throw PanelError("Invalid panel data.") }
                return value
            } ?? nil
            return value as Any? ?? NSNull()
        case "storageWrite":
            guard let value = p["value"] as? String, value.utf8.count <= Self.textLimit else { throw PanelError("Panel data is too large.") }
            guard try withPanelDataParent(p, { directory, name in
                try writePanelData(Data(value.utf8), in: directory, name: name)
            }) != nil else { throw PanelError("The panel data folder was not found.") }
        case "storageRemove":
            _ = try withPanelDataParent(p) { directory, name in
                guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else {
                    throw PanelError("Panel data could not be removed.")
                }
            }
        case "saveFile":
            guard let name = p["suggestedName"] as? String, let data = p["data"] as? String,
                  data.utf8.count <= Self.textLimit,
                  case .string(let permission) = panel.permissions["localFileSystem"],
                  ["request", "fullAccess"].contains(permission) else { throw PanelError("Invalid settings export.") }
            let picker = NSSavePanel()
            picker.nameFieldStringValue = String(name.prefix(100))
            guard picker.runModal() == .OK, let output = picker.url else { return false }
            try Data(data.utf8).write(to: output, options: .atomic)
        case "openExternal":
            guard let value = p["url"] as? String, let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(), ["https", "mailto"].contains(scheme),
                  case .object(let config) = panel.permissions["launchProcess"],
                  case .array(let schemes) = config["schemes"],
                  schemes.contains(where: { if case .string(let permission) = $0 { return permission == scheme }; return false }) else {
                throw PanelError("The panel has no permission to open this link.")
            }
            return NSWorkspace.shared.open(url)
        default: throw PanelError("Unsupported UXP panel operation.")
        }
        return true
    }

    /// Use the editor's registered menu handler. Its enabled flag may still describe the
    /// preceding frame after Undo; the command dispatcher validates the current history.
    private static func invokeHistoryShortcut(in menu: NSMenu, redo: Bool) -> Bool {
        menu.update()
        let modifiers: NSEvent.ModifierFlags = redo ? [.command, .shift] : .command
        for (index, item) in menu.items.enumerated() {
            if item.keyEquivalent.lowercased() == "z",
               item.keyEquivalentModifierMask.intersection([.command, .shift, .control, .option]) == modifiers {
                if let action = item.action, let target = item.target as? NSObject, target.responds(to: action) {
                    return NSApp.sendAction(action, to: target, from: item)
                }
                guard item.isEnabled else { return false }
                menu.performActionForItem(at: index)
                return true
            }
            if let submenu = item.submenu, invokeHistoryShortcut(in: submenu, redo: redo) { return true }
        }
        return false
    }

    private func readPanelData(at path: URL, limit: Int) throws -> Data? {
        if !FileManager.default.fileExists(atPath: path.path) { return nil }
        let fd = Darwin.open(path.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PanelError("Panel data could not be read.") }
        return try readPanelData(fileDescriptor: fd, limit: limit)
    }

    private func readPanelData(fileDescriptor fd: Int32, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw PanelError("Invalid panel data.") }
        guard info.st_size <= limit else {
            throw PanelError("This panel file is \(info.st_size.formatted()) bytes. The limit is \(limit.formatted()) bytes.")
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw PanelError("Invalid panel data.") }
        return data
    }

    private func readStorageFile(_ parameters: [String: Any], limit: Int) throws -> Data {
        guard let data = try withPanelDataParent(parameters, { directory, name in
            let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw PanelError("The panel file could not be opened.") }
            return try readPanelData(fileDescriptor: fd, limit: limit)
        }) else { throw PanelError("The panel file could not be found.") }
        return data
    }

    private func readStoragePreview(_ parameters: [String: Any],
                                    replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        do {
            guard panel.id == "com.sesohq.everythingpack", panel.version == "1.1.1",
                  parameters["grant"] != nil, localPreviewTasks.count < 2 else {
                throw PanelError("The saved image preview is unavailable.")
            }
            guard let (file, length) = try withPanelDataParent(parameters, { directory, name -> (FileHandle, Int) in
                let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw PanelError("The saved image could not be opened.") }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      (1...Self.binaryLimit).contains(Int(info.st_size)) else {
                    throw PanelError("The saved image is unavailable or exceeds the preview limit.")
                }
                return (handle, Int(info.st_size))
            }) else { throw PanelError("The saved image could not be found.") }

            let id = UUID()
            let decode = Task.detached(priority: .utility) {
                defer { try? file.close() }
                try Task.checkCancellation()
                return try PanelLocalPreview.make(file: file, length: length).base64EncodedString()
            }
            localPreviewTasks[id] = Task { @MainActor [weak self] in
                defer { self?.localPreviewTasks.removeValue(forKey: id) }
                do {
                    let result = try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
                    try Task.checkCancellation()
                    replyHandler(["base64": result], nil)
                } catch {
                    replyHandler(nil, error.localizedDescription)
                }
            }
        } catch {
            replyHandler(nil, error.localizedDescription)
        }
    }

    private func placementAsset(_ parameters: [String: Any]) throws -> NativeActionWorkspace.Asset {
        if let local = parameters["assetFile"] as? [String: Any],
           local["grant"] != nil || local["temporary"] as? Bool == true,
           let path = local["path"] as? String,
           ["psd", "png", "jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased()) {
            return .init(path: path, data: try readStorageFile(local, limit: Self.binaryLimit), immutable: false)
        }
        guard let path = parameters["assetPath"] as? String, path.utf8.count <= 4_096,
              ["psd", "png", "jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased()),
              let data = try panel.asset(path) else {
            throw PanelError("Use a panel file token for a PSD, PNG, or JPEG image.")
        }
        return .init(path: path, data: data)
    }

    private func validateDownloadedPlacement(_ descriptor: [String: JSONValue]) throws {
        let fields: Set<String> = ["_obj", "_isCommand", "_options", "null", "linked", "freeTransformCenterState", "offset"]
        let center: JSONValue = .object(["_enum": .string("quadCenterState"), "_value": .string("QCSAverage")])
        let zero: JSONValue = .object(["_unit": .string("pixelsUnit"), "_value": .integer(0)])
        let offset: JSONValue = .object(["_obj": .string("offset"), "horizontal": zero, "vertical": zero])
        guard descriptor["_obj"] == .string("placeEvent"), Set(descriptor.keys).isSubset(of: fields),
              descriptor["linked"] == nil || descriptor["linked"] == .boolean(false),
              descriptor["_options"] == nil || descriptor["_options"] == .object(["dialogOptions": .string("dontDisplay")]),
              case .object(let reference) = descriptor["null"], reference["_kind"] == .string("local"),
              case .string = reference["_path"],
              descriptor["freeTransformCenterState"] == center, descriptor["offset"] == offset else {
            throw PanelError("Downloaded assets need centered, embedded placement with no offset.")
        }
        if let isCommand = descriptor["_isCommand"], case .boolean = isCommand { return }
        guard descriptor["_isCommand"] == nil else { throw PanelError("The place action is invalid.") }
    }

    private func writePanelData(_ data: Data, in directory: Int32, name: String) throws {
        let temporary = ".plugincraft-\(UUID().uuidString).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PanelError("Panel data could not be written.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlinkat(directory, temporary, 0) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(directory, temporary, directory, name) == 0 else { throw PanelError("Panel data could not be saved.") }
    }

    private func createPanelDataFolder(_ parameters: [String: Any], allowExisting: Bool) throws {
        guard try withPanelDataParent(parameters, { directory, name in
            if mkdirat(directory, name, 0o700) == 0 { return }
            if errno == EEXIST, allowExisting {
                var info = stat()
                if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                   info.st_mode & S_IFMT == S_IFDIR { return }
            }
            throw PanelError("The panel data folder could not be created.")
        }) != nil else { throw PanelError("The parent panel data folder was not found.") }
    }

    private func panelFolderGrants() throws -> PanelFolderGrants {
        guard case .string(let permission) = panel.permissions["localFileSystem"],
              ["request", "fullAccess"].contains(permission) else {
            throw PanelError("This plug-in has not requested permission to choose folders.")
        }
        return PanelFolderGrants(directory: try pluginSupportDirectory().appendingPathComponent("Folder Grants", isDirectory: true),
                                 fingerprint: panel.fingerprint)
    }

    private func checkPickedFolderScope(_ folder: URL) throws {
        var privateDirectories = [try pluginSupportDirectory()]
        if let profile = ProcessInfo.processInfo.environment["PHOTOCRAFT_CONFIG_DIR"], !profile.isEmpty {
            privateDirectories.append(URL(fileURLWithPath: profile).appendingPathComponent("PluginCraft", isDirectory: true))
        }
        func components(_ url: URL) -> [String] {
            url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.map { $0.lowercased() }
        }
        let chosen = components(folder)
        guard !privateDirectories.map(components).contains(where: { $0.starts(with: chosen) || chosen.starts(with: $0) }) else {
            throw PanelError("Choose a folder outside PluginCraft’s settings, such as a folder in Documents.")
        }
    }

    private func pickPanelFolder() throws -> Any {
        let grants = try panelFolderGrants()
        let picker = NSOpenPanel()
        picker.title = "Choose a Folder"
        picker.prompt = "Select Folder"
        picker.message = "Choose a folder that \(panel.name) may use."
        picker.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let folder = picker.url else { return NSNull() }
        try checkPickedFolderScope(folder)
        return pickedFolderEntry(try grants.grant(folder), path: "", kind: "folder")
    }

    private func pickedFolderEntry(_ grant: PanelFolderGrants.Grant, path: String, kind: String) -> [String: String] {
        let url = path.isEmpty ? grant.root : grant.root.appendingPathComponent(path, isDirectory: kind == "folder")
        return ["id": grant.id, "path": path, "kind": kind, "name": url.lastPathComponent,
                "nativePath": url.path, "url": url.absoluteString]
    }

    private func panelDataEntryKind(_ parameters: [String: Any]) throws -> String? {
        if parameters["path"] as? String == "" {
            if parameters["grant"] != nil || parameters["temporary"] != nil {
                Darwin.close(try openPanelDataRoot(parameters))
            }
            return "folder"
        }
        return try withPanelDataParent(parameters) { directory, name -> String? in
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw PanelError("Panel data could not be inspected.")
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG: return "file"
            case S_IFDIR: return "folder"
            default: return nil
            }
        } ?? nil
    }

    private func panelDataPathParts(_ path: String) -> [Substring]? {
        guard path.utf8.count <= 1_024 else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, parts.count <= 24,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 120 &&
                  $0.rangeOfCharacter(from: .controlCharacters) == nil && !$0.contains(":") && !$0.contains("\\") }),
              first.lowercased() != Self.webStorageFile && first.lowercased() != ".browser-local-storage.lock" else {
            return nil
        }
        return parts
    }

    private func listPanelDataEntries(_ parameters: [String: Any]) throws -> [[String: String]] {
        guard let path = parameters["path"] as? String else { throw PanelError("Invalid panel data path.") }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        if path.isEmpty {
            return try listPanelDataDirectory(openPanelDataRoot(parameters), path: path)
        }
        guard let entries = try withPanelDataParent(parameters, { directory, name in
            try listPanelDataDirectory(openat(directory, name, flags), path: path)
        }) else { throw PanelError("The panel data folder was not found.") }
        return entries
    }

    private func listPanelDataDirectory(_ fd: Int32, path: String) throws -> [[String: String]] {
        guard fd >= 0 else { throw PanelError("The panel data folder could not be opened.") }
        guard let directory = fdopendir(fd) else {
            Darwin.close(fd)
            throw PanelError("The panel data folder could not be listed.")
        }
        defer { closedir(directory) } // closedir also closes the descriptor.

        let prefix = path.isEmpty ? "" : path + "/"
        var entries: [(name: String, kind: String, size: Int64?)] = []
        var visited = 0
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                guard errno == 0 else { throw PanelError("The panel data folder could not be listed.") }
                break
            }
            visited += 1
            guard visited <= 4_098 else { throw PanelError("The panel data folder has too many entries.") }

            let capacity = Int(item.pointee.d_namlen) + 1
            let candidate = withUnsafePointer(to: &item.pointee.d_name) { name in
                name.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }
            guard let name = candidate, panelDataPathParts(prefix + name) != nil else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw PanelError("The panel data entry could not be inspected.")
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG: entries.append((name, "file", info.st_size))
            case S_IFDIR: entries.append((name, "folder", nil))
            default: break
            }
        }
        return entries.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }.map { row in
            var entry = ["name": row.name, "kind": row.kind]
            if let size = row.size { entry["size"] = String(size) }
            return entry
        }
    }

    private func withPanelDataParent<T>(_ parameters: [String: Any], _ perform: (Int32, String) throws -> T) throws -> T? {
        guard let path = parameters["path"] as? String,
              let parts = panelDataPathParts(path), let leaf = parts.last else {
            throw PanelError("Invalid panel data path.")
        }
        var directory = try openPanelDataRoot(parameters)
        defer { Darwin.close(directory) }
        // Resolve every component relative to an open directory. A symlink or a rename
        // during traversal cannot redirect the request through a different path.
        for part in parts.dropLast() {
            let next = openat(directory, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                if errno == ENOENT { return nil }
                throw PanelError("The panel data folder could not be opened.")
            }
            Darwin.close(directory)
            directory = next
        }
        return try perform(directory, String(leaf))
    }

    private func openPanelDataRoot(_ parameters: [String: Any]) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        if let value = parameters["temporary"] {
            guard value as? Bool == true, parameters["grant"] == nil else {
                throw PanelError("Invalid temporary panel storage scope.")
            }
            if temporaryFolder == nil {
                let path = FileManager.default.temporaryDirectory.appendingPathComponent("plugincraft-panel-\(UUID().uuidString)",
                                                                                      isDirectory: true)
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                temporaryFolder = path
            }
            guard let temporaryFolder else { throw PanelError("Temporary panel storage is unavailable.") }
            let fd = Darwin.open(temporaryFolder.path, flags)
            guard fd >= 0 else { throw PanelError("The temporary panel folder could not be opened.") }
            return fd
        }
        if let value = parameters["grant"] {
            guard let id = value as? String else { throw PanelError("Invalid panel folder permission.") }
            let grant = try panelFolderGrants().resolve(id: id)
            try checkPickedFolderScope(grant.root)
            let fd = Darwin.open(grant.root.path, flags)
            var info = stat()
            guard fd >= 0 else { throw PanelError("The selected folder could not be opened.") }
            guard fstat(fd, &info) == 0, UInt64(UInt32(bitPattern: info.st_dev)) == grant.device,
                  info.st_ino == grant.inode else {
                Darwin.close(fd)
                throw PanelError("The selected folder changed. Choose it again.")
            }
            return fd
        }
        let root = try panelStorageRoot()
        let fd = Darwin.open(root.path, flags)
        guard fd >= 0 else { throw PanelError("The panel data folder could not be opened.") }
        return fd
    }

    private func readWebStorage() throws -> [[String]] {
        let path = try storagePath(["path": Self.webStorageFile])
        guard let data = try readPanelData(at: path, limit: Self.webStorageLimit) else { return [] }
        let entries = try JSONDecoder().decode([[String]].self, from: data)
        guard entries.count <= 512, entries.allSatisfy({ $0.count == 2 }),
              Set(entries.map { Data($0[0].utf8) }).count == entries.count else { throw PanelError("Invalid panel web storage.") }
        return entries
    }

    private func updateWebStorage(_ parameters: [String: Any]) throws {
        let key = parameters["key"] as? String
        guard let kind = parameters["kind"] as? String, ["set", "remove", "clear"].contains(kind),
              kind == "clear" || (key.map { $0.utf8.count <= Self.webStorageLimit } ?? false) else {
            throw PanelError("Invalid panel web storage update.")
        }
        let lockPath = try storagePath(["path": ".browser-local-storage.lock"])
        let lock = Darwin.open(lockPath.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK, 0o600)
        guard lock >= 0 else { throw PanelError("The panel web storage could not be locked.") }
        defer { Darwin.close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw PanelError("Invalid panel web storage lock.")
        }
        // Merge the operation under a file lock so independently opened panels do not
        // discard one another's updates to other keys.
        var entries = kind == "clear" ? [] : (try? readWebStorage()) ?? []
        if let key, kind != "clear" {
            let index = entries.firstIndex { $0[0].utf8.elementsEqual(key.utf8) }
            if kind == "set" {
                guard let value = parameters["value"] as? String, value.utf8.count <= Self.webStorageLimit else {
                    throw PanelError("Panel web storage value is too large.")
                }
                if let index { entries[index][1] = value }
                else { entries.append([key, value]) }
            } else if let index { entries.remove(at: index) }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(entries)
        guard entries.count <= 512, data.count <= Self.webStorageLimit else { throw PanelError("Panel web storage is too large.") }
        let path = try storagePath(["path": Self.webStorageFile])
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    private func storagePath(_ parameters: [String: Any]) throws -> URL {
        guard let name = parameters["path"] as? String, (1...120).contains(name.utf8.count),
              name != ".", name != "..", name.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
              }) else { throw PanelError("Invalid panel data filename.") }
        return try panelStorageRoot().appendingPathComponent(name)
    }

    private func panelStorageRoot() throws -> URL {
        let dir = try pluginSupportDirectory().appendingPathComponent("Panels/\(panel.fingerprint)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard dir.resolvingSymlinksInPath().path == dir.path else { throw PanelError("Invalid panel storage directory.") }
        return dir
    }

    private func pluginSupportDirectory() throws -> URL {
        let directory = PluginCraftSupport.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func chunk(_ data: Data, _ parameters: [String: Any], limit: Int = chunkLimit) throws -> [String: Any] {
        let range = try chunkRange(data.count, parameters, limit: limit)
        return ["size": data.count, "base64": data[range].base64EncodedString()]
    }

    private func chunkRange(_ count: Int, _ parameters: [String: Any], limit: Int = chunkLimit) throws -> Range<Int> {
        guard let offset = parameters["offset"] as? Int, (0...count).contains(offset),
              let length = parameters["length"] as? Int, (1...limit).contains(length) else {
            throw PanelError("Invalid panel buffer range.")
        }
        return offset..<(offset + min(length, count - offset))
    }

    private func networkRequest(_ p: [String: Any]) throws -> URLRequest {
        guard let address = p["url"] as? String,
              let url = PanelNetworkPolicy.requestURL(address, packageID: panel.id, permissions: panel.permissions),
              let method = p["method"] as? String, ["GET", "POST", "HEAD"].contains(method) else {
            throw PanelError("The panel has no permission for this network request.")
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        let permitted = ["authorization", "apikey", "content-type", "accept", "prefer", "x-client-info"]
        for (name, value) in (p["headers"] as? [String: String] ?? [:]) where permitted.contains(name.lowercased()) {
            guard value.utf8.count <= 8_192, value.rangeOfCharacter(from: .newlines) == nil else { throw PanelError("Invalid request header.") }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body = p["body"] as? String {
            guard method == "POST", body.utf8.count <= Self.textLimit else { throw PanelError("Invalid request body.") }
            request.httpBody = Data(body.utf8)
        }
        return request
    }

    private func requestNetwork(_ parameters: [String: Any],
                                replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        do {
            guard networkTasks.count < 8 else { throw PanelError("Too many pending panel network requests.") }
            let request = try networkRequest(parameters)
            let route = request.url.map {
                PanelNetworkPolicy.isAssetDownload($0, method: request.httpMethod ?? "", packageID: panel.id)
            } ?? false
            let asset = request.url.map {
                PanelNetworkPolicy.usesAssetTransfer($0, method: request.httpMethod ?? "", packageID: panel.id)
            } ?? false
            let redirectPermissions = route && parameters["redirect"] as? String == "follow" ? panel.permissions : nil
            let cacheMode = parameters["cache"] as? String
            let isPreview = route && request.url.map { PanelNetworkPolicy.isPreviewDownload($0, permissions: panel.permissions) } == true
            let preview = isPreview ? previewKey(request, mode: cacheMode, followsRedirect: redirectPermissions != nil) : nil
            let suppliedID = parameters["progressID"] as? String
            let progressID = route && !isPreview ? suppliedID.flatMap {
                $0.isEmpty || $0.utf8.count > 16 || !$0.utf8.allSatisfy { (48...57).contains($0) } ? nil : $0
            } : nil
            if asset {
                guard largeNetworkRequests < 2 else { throw PanelError("Too many pending asset downloads.") }
                largeNetworkRequests += 1
            }
            let id = UUID()
            networkTasks[id] = Task { @MainActor [weak self] in
                defer {
                    self?.networkTasks.removeValue(forKey: id)
                    if asset { self?.largeNetworkRequests -= 1 }
                }
                do {
                    guard let self else { throw PanelError("The panel has closed.") }
                    self.reportAssetProgress(progressID, phase: "loading", bytes: 0, total: nil)
                    let limit = asset ? Self.binaryLimit : Self.textLimit
                    let response: NetworkReply
                    if let preview {
                        response = try await self.fetchPreview(request, limit: limit, permissions: redirectPermissions,
                                                               key: preview, reload: cacheMode == "reload" || cacheMode == "no-cache")
                    } else {
                        let report: (@Sendable (Int, Int?) -> Void)? = progressID.map { progressID in
                            { @Sendable [weak self] bytes, total in
                                Task { @MainActor in
                                    guard let self, self.networkTasks[id]?.isCancelled == false else { return }
                                    self.reportAssetProgress(progressID, phase: "receiving", bytes: bytes, total: total)
                                }
                            }
                        }
                        response = try await Self.fetch(request, limit: limit, assetRedirectPermissions: redirectPermissions,
                                                        progress: report, retriesAssetRequest: route)
                    }
                    try Task.checkCancellation()
                    var reply: [String: Any] = ["status": response.status, "headers": response.headers]
                    reply["progressID"] = progressID
                    if asset, !response.data.isEmpty {
                        reply["transfer"] = try self.retainBytes(response.data)
                    } else {
                        reply["base64"] = response.data.base64EncodedString()
                    }
                    self.reportAssetProgress(progressID, phase: response.status == 200 ? "ready" : "error",
                                             bytes: response.data.count, total: response.data.count)
                    replyHandler(reply, nil)
                } catch {
                    if !Task.isCancelled { self?.reportAssetProgress(progressID, phase: "error", bytes: 0, total: nil) }
                    replyHandler(nil, error.localizedDescription)
                }
            }
        } catch { replyHandler(nil, error.localizedDescription) }
    }

    private func cancelNetworkTasks() {
        for task in networkTasks.values { task.cancel() }
        networkTasks.removeAll()
        for preview in previewTasks.values { preview.task.cancel() }
        previewTasks.removeAll()
        for preview in localPreviewTasks.values { preview.cancel() }
        localPreviewTasks.removeAll()
        byteTransfers.removeAll()
        storageUploads.removeAll()
    }

    private func reportAssetProgress(_ id: String?, phase: String, bytes: Int, total: Int?) {
        guard let id, let webView else { return }
        webView.callAsyncJavaScript("globalThis.pluginCraftAssetProgress?.(id, phase, bytes, total)",
                                   arguments: ["id": id, "phase": phase, "bytes": bytes, "total": total as Any? ?? NSNull()],
                                   in: nil, in: .page, completionHandler: nil)
    }

    private func previewKey(_ request: URLRequest, mode: String?, followsRedirect: Bool) -> PanelPreviewCache.Key? {
        guard mode != "no-store", followsRedirect, let url = request.url,
              let authorization = request.value(forHTTPHeaderField: "Authorization"),
              authorization.hasPrefix("Bearer "), authorization.utf8.count > 7 else { return nil }
        return .init(panelFingerprint: panel.fingerprint, assetURL: url.absoluteString, authorization: authorization)
    }

    private func fetchPreview(_ request: URLRequest, limit: Int, permissions: [String: JSONValue]?,
                              key: PanelPreviewCache.Key, reload: Bool) async throws -> NetworkReply {
        if !reload, let cached = await PanelPreviewCache.shared.read(key), cached.data.count <= limit {
            return NetworkReply(status: 200, headers: ["content-type": cached.contentType], data: cached.data)
        }
        try Task.checkCancellation()
        if let existing = previewTasks[key] { return try await existing.task.value }

        let id = UUID()
        let task = Task {
            let reply = try await Self.fetch(request, limit: limit, assetRedirectPermissions: permissions, retriesAssetRequest: true)
            try Task.checkCancellation()
            if reply.status == 200, let contentType = reply.headers["content-type"], let expiry = reply.previewExpiry {
                let entry = PanelPreviewCache.Entry(data: reply.data, contentType: contentType)
                await PanelPreviewCache.shared.store(entry, for: key, expiresAt: expiry)
            }
            return reply
        }
        previewTasks[key] = (id, task)
        defer {
            if previewTasks[key]?.id == id { previewTasks.removeValue(forKey: key) }
        }
        return try await task.value
    }

    private func retainBytes(_ data: Data) throws -> [String: Any] {
        let retained = byteTransfers.values.reduce(0) { $0 + $1.count }
        guard byteTransfers.count < 8, data.count <= Self.binaryLimit,
              data.count <= 2 * Self.binaryLimit - retained else {
            throw PanelError("Finish the current panel transfers before starting another.")
        }
        let id = UUID().uuidString
        byteTransfers[id] = data
        return ["id": id, "size": data.count]
    }

    private struct NetworkReply: Sendable {
        let status: Int
        let headers: [String: String]
        let data: Data
        var previewExpiry: Date? = nil
    }

    nonisolated private static func fetch(_ request: URLRequest, limit: Int,
                                          assetRedirectPermissions: [String: JSONValue]?,
                                          progress: (@Sendable (Int, Int?) -> Void)? = nil,
                                          retriesAssetRequest: Bool = false) async throws -> NetworkReply {
        var (data, response) = try await PanelHTTPTransfer.load(request, limit: limit, progress: progress,
                                                               retriesAssetRequest: retriesAssetRequest)
        if response.statusCode == 302,
           let permissions = assetRedirectPermissions, let origin = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let destination = PanelNetworkPolicy.assetRedirectURL(location, from: origin, permissions: permissions) {
            try Task.checkCancellation()
            // Start a new request so no credentials or caller headers cross to the CDN.
            var asset = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData,
                                   timeoutInterval: request.timeoutInterval)
            asset.httpMethod = "GET"
            (data, response) = try await PanelHTTPTransfer.load(asset, limit: limit, progress: progress,
                                                                retriesAssetRequest: retriesAssetRequest)
        }
        guard (200...599).contains(response.statusCode), !(300...399).contains(response.statusCode) else {
            throw PanelError("The panel’s network service returned an unsupported response.")
        }
        let headers = response.value(forHTTPHeaderField: "Content-Type").map { ["content-type": $0] } ?? [:]
        let expiry = response.url == request.url || response.value(forHTTPHeaderField: "Vary")?.contains("*") == true
            ? nil : PanelNetworkPolicy.previewExpiry(cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
                                                    age: response.value(forHTTPHeaderField: "Age"))
        return NetworkReply(status: response.statusCode, headers: headers, data: data, previewExpiry: expiry)
    }
}

private enum ForegroundSubjectMask {
    static func make(pixels: Data, width: Int, height: Int) throws -> Data {
        guard #available(macOS 14, *) else {
            throw PanelError("Automatic subject selection requires macOS 14 or later. Use a cutout layer with transparency.")
        }
        try Task.checkCancellation()
        guard let provider = CGDataProvider(data: pixels as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else {
            throw PanelError("The layer could not be read for automatic subject selection.")
        }
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        try Task.checkCancellation()
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
            throw PanelError("No subject was found in this layer. Use a cutout layer with transparency.")
        }
        let buffer = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
        let mask = try grayscale(buffer, width: width, height: height)
        try Task.checkCancellation()
        guard mask.contains(where: { $0 != 0 }) else {
            throw PanelError("No subject was found in this layer. Use a cutout layer with transparency.")
        }
        return mask
    }

    private static func grayscale(_ buffer: CVPixelBuffer, width: Int, height: Int) throws -> Data {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let bytesPerSample: Int
        switch format {
        case kCVPixelFormatType_OneComponent8: bytesPerSample = 1
        case kCVPixelFormatType_OneComponent16Half: bytesPerSample = 2
        case kCVPixelFormatType_OneComponent32Float: bytesPerSample = 4
        default: throw PanelError("Automatic subject selection returned an unsupported mask format.")
        }
        guard !CVPixelBufferIsPlanar(buffer), CVPixelBufferGetWidth(buffer) == width,
              CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw PanelError("Automatic subject selection returned an invalid mask.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard rowBytes >= width * bytesPerSample, let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw PanelError("The automatic subject mask could not be read.")
        }
        var mask = Data(count: width * height)
        mask.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            for y in 0..<height {
                // The upright Vision image buffer and the captured RGBA share top-first rows.
                // Use the buffer stride since Vision can pad each row.
                let row = base.advanced(by: y * rowBytes)
                if format == kCVPixelFormatType_OneComponent8 {
                    let start = y * width
                    output[start..<(start + width)].copyBytes(from: UnsafeRawBufferPointer(start: row, count: width))
                    continue
                }
                for x in 0..<width {
                    let offset = x * bytesPerSample
                    let sample = format == kCVPixelFormatType_OneComponent32Float
                        ? row.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        : halfSample(row.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                    output[y * width + x] = sample.isFinite ? UInt8((min(1, max(0, sample)) * 255).rounded()) : 0
                }
            }
        }
        return mask
    }

    // Decode the half-precision Core Video channel on Intel as well as Apple silicon.
    private static func halfSample(_ bits: UInt16) -> Float {
        let exponent = Int32((bits >> 10) & 0x1f)
        guard bits & 0x8000 == 0, exponent != 0x1f else { return 0 }
        let fraction = bits & 0x03ff
        return exponent == 0 ? scalbnf(Float(fraction), -24) : scalbnf(Float(fraction | 0x0400), exponent - 25)
    }
}

private struct PanelMenuSelection {
    let panelID: String
    let itemID: String
    let navigation: WKNavigation
}

private struct PanelMenuItem: Decodable {
    let id: String
    let title: String
    let enabled: Bool
    let checked: Bool
    let children: [PanelMenuItem]

    static func decode(_ value: Any) -> [Self] {
        guard let json = value as? String, json.utf8.count <= 300 * 1_024,
              let menu = try? JSONDecoder().decode([Self].self, from: Data(json.utf8)) else { return [] }
        var remaining = 128
        return valid(menu, depth: 0, remaining: &remaining) && menu.contains(where: { $0.id != "-" }) ? menu : []
    }

    private static func valid(_ items: [Self], depth: Int, remaining: inout Int) -> Bool {
        guard items.count <= remaining, depth < 4 || items.isEmpty else { return false }
        remaining -= items.count
        for item in items {
            guard !item.id.isEmpty, !item.title.isEmpty, item.id.utf8.count <= 512, item.title.utf8.count <= 512,
                  valid(item.children, depth: depth + 1, remaining: &remaining) else { return false }
        }
        return true
    }
}

@MainActor
private final class PanelAssets: NSObject, WKURLSchemeHandler {
    let panel: CCXPackage.Panel
    private var mainOverride: Data?

    init(panel: CCXPackage.Panel) {
        self.panel = panel
        // Retratone's entry script reads controls declared further down the HTML file.
        // Let WebKit build those controls before evaluating the script.
        if panel.id == "df770c28", panel.main == "index.html",
           let data = panel.assets[panel.main], var html = String(data: data, encoding: .utf8),
           let tag = html.range(of: #"<script src="index.js">"#) {
            html.replaceSubrange(tag, with: #"<script defer src="index.js">"#)
            mainOverride = Data(html.utf8)
        }
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "panel", (task.request.httpMethod ?? "GET") == "GET",
              let data = try? asset(String(url.path.dropFirst())) else {
            task.didFailWithError(PanelError("Panel asset not found."))
            return
        }
        let type = UTType(filenameExtension: url.pathExtension)
        let mime = type?.preferredMIMEType ?? "application/octet-stream"
        let textEncoding = type?.conforms(to: .text) == true ? "utf-8" : nil
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: textEncoding))
        task.didReceive(data)
        task.didFinish()
    }

    private func asset(_ path: String) throws -> Data? {
        if path == panel.main, let mainOverride { return mainOverride }
        return try panel.asset(path)
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
