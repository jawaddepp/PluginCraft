import AppKit
import Darwin
import UniformTypeIdentifiers
import WebKit

struct UXPPanelHost {
    static let maxPixels = 4_000_000
    let panel: CCXPackage.Panel

    func apply(input: URL, output: URL, editorWindowNumber: Int? = nil) throws -> Bool {
        let image = try UXPPixels(input: input)
        guard image.height <= Self.maxPixels / image.width else { throw PanelError("HTML panels currently support canvases up to 4 megapixels.") }
        let result = PanelResult()
        let panel = panel
        let width = image.width
        let height = image.height
        let pixels = image.rgba
        DispatchQueue.main.async {
            PanelWindow(panel: panel, width: width, height: height, pixels: pixels,
                        result: result, editorWindowNumber: editorWindowNumber).open()
        }
        guard let rgba = try result.wait() else { return false }
        try image.save(rgba: rgba, output: output)
        return true
    }
}

private struct PanelError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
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
    private static let textLimit = 2 * 1_024 * 1_024
    private let panel: CCXPackage.Panel
    private let width: Int
    private let height: Int
    private let pixels: Data
    private let result: PanelResult
    private let editorWindowNumber: Int?
    private var window: NSWindow?
    private var embeddedView: NSView?
    private var webView: WKWebView?
    private var committed: Data?
    private var finished = false

    init(panel: CCXPackage.Panel, width: Int, height: Int, pixels: Data, result: PanelResult, editorWindowNumber: Int?) {
        self.panel = panel
        self.width = width
        self.height = height
        self.pixels = pixels
        self.result = result
        self.editorWindowNumber = editorWindowNumber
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
        configuration.setURLSchemeHandler(PanelAssets(assets: panel.assets), forURLScheme: Self.scheme)
        let controller = configuration.userContentController
        controller.add(rules)
        controller.addScriptMessageHandler(self, contentWorld: .page, name: "pluginCraft")

        struct Configuration: Encodable {
            let width: Int
            let height: Int
            let layerName: String
            let panelID: String
            let assets: [String]
            let permissions: [String: JSONValue]
        }
        let config = Configuration(width: width, height: height, layerName: "PhotoCraft layer", panelID: panel.panelID,
                                   assets: panel.assets.keys.sorted(), permissions: panel.permissions)
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        controller.addUserScript(WKUserScript(source: "globalThis.pluginCraftConfig = \(json);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        for resource in ["bootstrap", "photoshop", "uxp"] {
            guard let path = Bundle.main.url(forResource: resource, withExtension: "js", subdirectory: "PanelRuntime") else {
                throw PanelError("The UXP panel runtime is missing. Rebuild PluginCraft.")
            }
            let source = try String(contentsOf: path, encoding: .utf8)
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        self.webView = webView
        var location = URLComponents()
        location.scheme = Self.scheme
        location.host = "panel"
        location.path = "/" + panel.main
        guard let url = location.url else { throw PanelError("The CCX has an invalid panel URL.") }
        if let editorWindowNumber {
            guard let editor = NSApp.window(withWindowNumber: editorWindowNumber), let content = editor.contentView else {
                throw PanelError("The PhotoCraft editor window is no longer open.")
            }
            embed(webView, in: content, editor: editor)
        } else {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_120, height: 760),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "\(panel.name) — PluginCraft"
            window.minSize = NSSize(width: 360, height: 440)
            window.contentView = webView
            window.delegate = self
            window.isReleasedWhenClosed = false
            self.window = window
            window.center()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        webView.load(URLRequest(url: url))
    }

    private func embed(_ webView: WKWebView, in content: NSView, editor: NSWindow) {
        let dock = NSVisualEffectView()
        dock.material = .sidebar
        dock.blendingMode = .withinWindow
        dock.translatesAutoresizingMaskIntoConstraints = false
        dock.setAccessibilityLabel("PluginCraft panel")
        let title = NSTextField(labelWithString: panel.name)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        let close = NSButton(title: "Close", target: self, action: #selector(closeEmbeddedPanel))
        close.bezelStyle = .rounded
        close.controlSize = .small
        for view in [title, close, webView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            dock.addSubview(view)
        }
        let preferred = dock.widthAnchor.constraint(equalToConstant: 480)
        preferred.priority = .defaultHigh
        content.addSubview(dock, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            dock.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            dock.topAnchor.constraint(equalTo: content.topAnchor, constant: 54),
            dock.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            dock.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.72), preferred,
            title.leadingAnchor.constraint(equalTo: dock.leadingAnchor, constant: 12),
            title.centerYAnchor.constraint(equalTo: close.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: close.leadingAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: dock.trailingAnchor, constant: -10),
            close.topAnchor.constraint(equalTo: dock.topAnchor, constant: 7),
            webView.topAnchor.constraint(equalTo: close.bottomAnchor, constant: 7),
            webView.leadingAnchor.constraint(equalTo: dock.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: dock.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: dock.bottomAnchor),
        ])
        embeddedView = dock
        NotificationCenter.default.addObserver(self, selector: #selector(editorWillClose),
                                               name: NSWindow.willCloseNotification, object: editor)
        editor.makeFirstResponder(webView)
    }

    @objc private func closeEmbeddedPanel() { end(.success(nil)) }
    @objc private func editorWillClose() { end(.success(nil)) }

    func windowWillClose(_ notification: Notification) { end(.success(nil), close: false) }

    private func end(_ outcome: Result<Data?, Error>, close: Bool = true) {
        guard !finished else { return }
        finished = true
        NotificationCenter.default.removeObserver(self)
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "pluginCraft", contentWorld: .page)
        embeddedView?.removeFromSuperview()
        embeddedView = nil
        if close { window?.close() }
        webView = nil
        window = nil
        result.finish(outcome)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame != nil, action.request.url?.scheme == Self.scheme,
              action.request.url?.host == "panel" else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        end(.failure(error))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            do { _ = try await webView.callAsyncJavaScript("return await globalThis.pluginCraftShowPanel()", arguments: [:], in: nil, contentWorld: .page) }
            catch { if !self.finished { self.end(.failure(error)) } }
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
            do {
                let request = try networkRequest(parameters)
                Task { @MainActor in
                    do { replyHandler(try await self.fetch(request), nil) }
                    catch { replyHandler(nil, error.localizedDescription) }
                }
            } catch { replyHandler(nil, error.localizedDescription) }
            return
        }
        do {
            let answer = try handle(operation, parameters: parameters)
            replyHandler(answer, nil)
            if operation == "finishCommit", let committed { end(.success(committed)) }
        } catch { replyHandler(nil, error.localizedDescription) }
    }

    private func handle(_ operation: String, parameters p: [String: Any]) throws -> Any {
        switch operation {
        case "pixels": return try chunk(pixels, p)
        case "assetRead":
            guard let path = p["path"] as? String, let asset = panel.assets[path] else { throw PanelError("Panel asset not found.") }
            return try chunk(asset, p)
        case "beginCommit":
            guard committed == nil else { throw PanelError("An Apply operation is already in progress.") }
            committed = Data(capacity: pixels.count)
        case "commitChunk":
            guard let offset = p["offset"] as? Int, offset == committed?.count,
                  let encoded = p["base64"] as? String, encoded.utf8.count <= 4 * (Self.chunkLimit + 2) / 3,
                  let bytes = Data(base64Encoded: encoded), let count = committed?.count,
                  !bytes.isEmpty, bytes.count <= min(Self.chunkLimit, pixels.count - count) else {
                throw PanelError("Invalid Apply pixel chunk.")
            }
            committed?.append(bytes)
        case "finishCommit":
            guard committed?.count == pixels.count else { throw PanelError("Apply returned an incomplete image.") }
        case "storageRead":
            let path = try storagePath(p)
            if !FileManager.default.fileExists(atPath: path.path) { return NSNull() }
            let fd = Darwin.open(path.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw PanelError("Panel data could not be read.") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let data = try handle.read(upToCount: Self.textLimit + 1), data.count <= Self.textLimit,
                  let value = String(data: data, encoding: .utf8) else { throw PanelError("Invalid panel data.") }
            return value
        case "storageWrite":
            guard let value = p["value"] as? String, value.utf8.count <= Self.textLimit else { throw PanelError("Panel data is too large.") }
            try Data(value.utf8).write(to: storagePath(p), options: .atomic)
        case "storageRemove":
            let path = try storagePath(p)
            if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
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

    private func storagePath(_ parameters: [String: Any]) throws -> URL {
        guard let name = parameters["path"] as? String, (1...120).contains(name.utf8.count),
              name != ".", name != "..", name.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
              }) else { throw PanelError("Invalid panel data filename.") }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = support.appendingPathComponent("PluginCraft/Panels/\(panel.fingerprint)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard dir.resolvingSymlinksInPath().path == dir.path else { throw PanelError("Invalid panel storage directory.") }
        return dir.appendingPathComponent(name)
    }

    private func chunk(_ data: Data, _ parameters: [String: Any]) throws -> [String: Any] {
        guard let offset = parameters["offset"] as? Int, (0...data.count).contains(offset),
              let length = parameters["length"] as? Int, (1...Self.chunkLimit).contains(length) else {
            throw PanelError("Invalid panel buffer range.")
        }
        let end = offset + min(length, data.count - offset)
        return ["size": data.count, "base64": data[offset..<end].base64EncodedString()]
    }

    private func networkRequest(_ p: [String: Any]) throws -> URLRequest {
        guard let address = p["url"] as? String, address.utf8.count <= 4_096,
              let parts = URLComponents(string: address), let url = parts.url,
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased(), host == "hldjbtfrlenmwfyzorpa.supabase.co",
              parts.port == nil || parts.port == 443,
              case .object(let network) = panel.permissions["network"], case .array(let domains) = network["domains"],
              domains.contains(where: {
                  guard case .string(let value) = $0, let allowed = URLComponents(string: value) else { return false }
                  return allowed.scheme?.lowercased() == "https" && allowed.host?.lowercased() == host &&
                    (allowed.port == nil || allowed.port == 443) && ["", "/"].contains(allowed.path)
              }), let method = p["method"] as? String, ["GET", "POST", "HEAD"].contains(method) else {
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

    private func fetch(_ request: URLRequest) async throws -> [String: Any] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, received) = try await session.bytes(for: request)
        guard let response = received as? HTTPURLResponse, (200...599).contains(response.statusCode),
              !(300...399).contains(response.statusCode), response.expectedContentLength <= Self.textLimit else {
            throw PanelError("The panel’s network service returned an unsupported response.")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.textLimit else { throw PanelError("The network response is too large.") }
            data.append(byte)
        }
        let headers = response.value(forHTTPHeaderField: "Content-Type").map { ["content-type": $0] } ?? [:]
        return ["status": response.statusCode, "headers": headers, "base64": data.base64EncodedString()]
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

@MainActor
private final class PanelAssets: NSObject, WKURLSchemeHandler {
    let assets: [String: Data]
    init(assets: [String: Data]) { self.assets = assets }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "panel", (task.request.httpMethod ?? "GET") == "GET",
              let data = assets[String(url.path.dropFirst())] else {
            task.didFailWithError(PanelError("Panel asset not found."))
            return
        }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
