import AppKit
import CoreFoundation
import WebKit

/// A remote site gets its own WebKit view and ephemeral data store. The local
/// CCX page remains the only view with PluginCraft's native message handler.
@MainActor
final class PanelRemoteWebViews {
    private static let publicSiteData = WKWebsiteDataStore.nonPersistent()
    private let policy: PanelRemoteWebPolicy
    private weak var parent: WKWebView?
    private var visible = false
    private var entries: [String: Entry] = [:]
    private var parkedPage: Entry?
    private var rulesTask: Task<WKContentRuleList, Error>?

    init(parent: WKWebView, packageID: String, permissions: [String: JSONValue]) {
        self.parent = parent
        policy = PanelRemoteWebPolicy(packageID: packageID, permissions: permissions)
    }

    func handle(_ params: [String: Any]) throws -> Bool {
        guard let id = params["id"] as? String, !id.isEmpty, id.utf8.count <= 10,
              id.utf8.allSatisfy({ (48...57).contains($0) }),
              let command = params["command"] as? String else {
            throw RemoteWebError("Invalid embedded web page request.")
        }
        switch command {
        case "show":
            guard let address = params["url"] as? String, let url = policy.url(address) else {
                throw RemoteWebError("This plug-in cannot open the embedded web page.")
            }
            guard let geometry = Geometry(params) else {
                throw RemoteWebError("Invalid embedded web page bounds.")
            }
            try show(id: id, address: address, url: url, geometry: geometry)
        case "hide":
            entries[id]?.geometry = nil
            entries[id]?.container?.isHidden = true
        case "remove":
            if let entry = entries.removeValue(forKey: id) {
                if entry.hasPage {
                    parkedPage?.close()
                    entry.container?.isHidden = true
                    parkedPage = entry
                } else {
                    entry.close()
                }
            }
        default:
            throw RemoteWebError("Invalid embedded web page operation.")
        }
        return true
    }

    func setVisible(_ value: Bool) {
        visible = value
        for entry in entries.values { layout(entry) }
    }

    func reset() {
        for entry in entries.values { entry.close() }
        entries.removeAll()
        parkedPage?.close()
        parkedPage = nil
    }

    private func show(id: String, address: String, url: URL, geometry: Geometry) throws {
        if let current = entries[id], current.address == address {
            current.geometry = geometry
            layout(current)
            return
        }
        entries.removeValue(forKey: id)?.close()
        guard entries.count < 2 else {
            throw RemoteWebError("Close another embedded web page before opening this one.")
        }
        if let parkedPage, parkedPage.address == address, parkedPage.hasPage {
            self.parkedPage = nil
            parkedPage.id = id
            parkedPage.geometry = geometry
            entries[id] = parkedPage
            layout(parkedPage)
            post(id, address: address, event: "loadstop", code: 0, message: "")
            return
        }
        let entry = Entry(id: id, address: address, url: url, geometry: geometry)
        entries[id] = entry
        let rules = rulesTask ?? Task { try await policy.compileRules() }
        rulesTask = rules
        Task { [weak self, weak entry] in
            do {
                let rules = try await rules.value
                guard let self, let entry, entries[id] === entry else { return }
                install(entry, id: id, rules: rules)
            } catch {
                guard let self, let entry, entries[id] === entry else { return }
                rulesTask = nil
                entries.removeValue(forKey: id)
                post(id, address: address, event: "loaderror", code: -1,
                     message: "The embedded page's web isolation could not initialize.")
            }
        }
    }

    private func install(_ entry: Entry, id: String, rules: WKContentRuleList) {
        guard let parent, let host = parent.superview else { return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = Self.publicSiteData
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(rules)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.setAccessibilityLabel("Embedded web page")
        let container = RemoteViewport(frame: .zero)
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.isHidden = true
        container.addSubview(view)
        host.addSubview(container, positioned: .above, relativeTo: parent)
        let delegate = RemoteNavigation(policy: policy) { [weak self, weak entry] event, code, message in
            guard let self, let entry else { return }
            entry.hasPage = event == "loadstop"
            guard entries[entry.id] === entry else { return }
            layout(entry)
            post(entry.id, address: entry.address, event: event, code: code, message: message)
        }
        entry.container = container
        entry.view = view
        entry.delegate = delegate
        view.navigationDelegate = delegate
        view.uiDelegate = delegate
        layout(entry)
        view.load(URLRequest(url: entry.url))
    }

    private func layout(_ entry: Entry) {
        guard let parent, let host = parent.superview, let container = entry.container,
              let view = entry.view, let geometry = entry.geometry, visible else {
            entry.container?.isHidden = true
            return
        }
        let scaleX = parent.bounds.width / geometry.viewport.width
        let scaleY = parent.bounds.height / geometry.viewport.height
        guard (0.125...8).contains(scaleX), (0.125...8).contains(scaleY) else {
            container.isHidden = true
            return
        }
        func frame(_ rect: CGRect) -> CGRect {
            let bounds = parent.bounds
            let x = bounds.minX + rect.minX * scaleX
            let y = parent.isFlipped ? bounds.minY + rect.minY * scaleY : bounds.maxY - rect.maxY * scaleY
            return CGRect(x: x, y: y, width: rect.width * scaleX, height: rect.height * scaleY)
        }
        let full = frame(geometry.bounds)
        let clipped = frame(geometry.clip).intersection(parent.bounds).intersection(full)
        guard !clipped.isNull, !clipped.isEmpty else {
            container.isHidden = true
            return
        }
        container.frame = parent.convert(clipped, to: host)
        view.frame = container.convert(parent.convert(full, to: host), from: host)
        let zoom = min(8, max(0.125, scaleX * geometry.contentScale))
        if abs(view.pageZoom - zoom) > 0.001 { view.pageZoom = zoom }
        container.clip(view.frame, corners: geometry.corners.map { CGSize(width: $0.width * scaleX, height: $0.height * scaleY) })
        container.isHidden = !entry.hasPage
    }

    private func post(_ id: String, address: String, event: String, code: Int, message: String) {
        parent?.callAsyncJavaScript(
            "globalThis.pluginCraftRemoteWebViewEvent?.(id, url, event, code, message)",
            arguments: ["id": id, "url": address, "event": event, "code": code, "message": message],
            in: nil, in: .page, completionHandler: nil
        )
    }

    private struct Geometry {
        let bounds: CGRect
        let clip: CGRect
        let viewport: CGSize
        let contentScale: CGFloat
        let corners: [CGSize]

        init?(_ values: [String: Any]) {
            func dimension(_ name: String, lower: Double, upper: Double) -> Double? {
                bounded(values[name], lower: lower, upper: upper)
            }
            func bounded(_ value: Any?, lower: Double, upper: Double) -> Double? {
                guard let raw = value as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
                      (lower...upper).contains(raw.doubleValue) else { return nil }
                return raw.doubleValue
            }
            guard let x = dimension("x", lower: -16_384, upper: 16_384),
                  let y = dimension("y", lower: -16_384, upper: 16_384),
                  let width = dimension("width", lower: 1, upper: 8_192),
                  let height = dimension("height", lower: 1, upper: 8_192),
                  let clipX = dimension("clipX", lower: 0, upper: 8_192),
                  let clipY = dimension("clipY", lower: 0, upper: 8_192),
                  let clipWidth = dimension("clipWidth", lower: 1, upper: 8_192),
                  let clipHeight = dimension("clipHeight", lower: 1, upper: 8_192),
                  let viewportWidth = dimension("viewportWidth", lower: 1, upper: 8_192),
                  let viewportHeight = dimension("viewportHeight", lower: 1, upper: 8_192),
                  let contentScale = dimension("contentScale", lower: 0.125, upper: 8),
                  let rawCorners = values["corners"] as? [Any], rawCorners.count == 8 else { return nil }
            let radii = rawCorners.compactMap { bounded($0, lower: 0, upper: 8_192) }
            guard radii.count == rawCorners.count else { return nil }
            bounds = CGRect(x: x, y: y, width: width, height: height)
            clip = CGRect(x: clipX, y: clipY, width: clipWidth, height: clipHeight)
            viewport = CGSize(width: viewportWidth, height: viewportHeight)
            self.contentScale = contentScale
            corners = stride(from: 0, to: radii.count, by: 2).map { CGSize(width: radii[$0], height: radii[$0 + 1]) }
        }
    }

    @MainActor
    private final class Entry {
        var id: String
        let address: String
        let url: URL
        var geometry: Geometry?
        var container: RemoteViewport?
        var view: WKWebView?
        var delegate: RemoteNavigation?
        var hasPage = false

        init(id: String, address: String, url: URL, geometry: Geometry) {
            self.id = id
            self.address = address
            self.url = url
            self.geometry = geometry
        }

        func close() {
            view?.navigationDelegate = nil
            view?.uiDelegate = nil
            view?.stopLoading()
            container?.removeFromSuperview()
        }
    }
}

@MainActor
private final class RemoteViewport: NSView {
    override var isFlipped: Bool { true }
    private let shape = CAShapeLayer()
    private var hitRegion: CGPath?

    func clip(_ rect: CGRect, corners: [CGSize]) {
        guard let layer, corners.count == 4,
              corners.contains(where: { $0.width > 0 && $0.height > 0 }) else {
            layer?.mask = nil
            hitRegion = nil
            return
        }
        let limits = Self.fittedCorners(corners, to: rect)
        let path = Self.roundedPath(rect, limits)
        hitRegion = path
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = layer.bounds
        shape.path = layer.isGeometryFlipped ? path : Self.roundedPath(
            CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height),
            [limits[3], limits[2], limits[1], limits[0]]
        )
        layer.mask = shape
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hitRegion, !hitRegion.contains(convert(point, from: superview)) { return nil }
        return super.hitTest(point)
    }

    private static func fittedCorners(_ corners: [CGSize], to rect: CGRect) -> [CGSize] {
        let factor = min(1,
                         rect.width / (corners[0].width + corners[1].width),
                         rect.width / (corners[2].width + corners[3].width),
                         rect.height / (corners[0].height + corners[3].height),
                         rect.height / (corners[1].height + corners[2].height))
        return corners.map { CGSize(width: $0.width * factor, height: $0.height * factor) }
    }

    private static func roundedPath(_ rect: CGRect, _ corners: [CGSize]) -> CGPath {
        let topLeft = corners[0], topRight = corners[1], bottomRight = corners[2], bottomLeft = corners[3]
        let path = CGMutablePath()
        func around(_ x: CGFloat, _ y: CGFloat, dx: CGFloat, dy: CGFloat, horizontal: Bool) {
            let start = CGPoint(x: x + (horizontal ? dx : 0), y: y + (horizontal ? 0 : dy))
            let end = CGPoint(x: x + (horizontal ? 0 : dx), y: y + (horizontal ? dy : 0))
            let k = 0.5522847498
            path.addLine(to: start)
            path.addCurve(to: end,
                          control1: CGPoint(x: start.x + (x - start.x) * k, y: start.y + (y - start.y) * k),
                          control2: CGPoint(x: end.x + (x - end.x) * k, y: end.y + (y - end.y) * k))
        }
        path.move(to: CGPoint(x: rect.minX + topLeft.width, y: rect.minY))
        around(rect.maxX, rect.minY, dx: -topRight.width, dy: topRight.height, horizontal: true)
        around(rect.maxX, rect.maxY, dx: -bottomRight.width, dy: -bottomRight.height, horizontal: false)
        around(rect.minX, rect.maxY, dx: bottomLeft.width, dy: -bottomLeft.height, horizontal: true)
        around(rect.minX, rect.minY, dx: topLeft.width, dy: topLeft.height, horizontal: false)
        path.closeSubpath()
        return path
    }
}

struct PanelRemoteWebPolicy: Sendable {
    let hosts: Set<String>

    init(packageID: String, permissions: [String: JSONValue]) {
        let approved: Set<String> = packageID == "com.sesohq.everythingpack"
            ? ["sesohq.com", "www.sesohq.com", "cdn.shopify.com"] : []
        guard case .object(let webview) = permissions["webview"], case .array(let domains) = webview["domains"] else {
            hosts = []
            return
        }
        switch webview["allow"] {
        case nil, .string("yes"):
            break
        default:
            hosts = []
            return
        }
        hosts = Set(domains.compactMap { value in
            guard case .string(let address) = value, let parts = URLComponents(string: address),
                  parts.path.isEmpty || parts.path == "/", parts.query == nil, parts.fragment == nil,
                  let host = Self.httpsHost(parts), approved.contains(host) else { return nil }
            return host
        })
    }

    func url(_ address: String) -> URL? {
        guard address.utf8.count <= 4_096, let parts = URLComponents(string: address),
              let host = Self.httpsHost(parts), hosts.contains(host) else { return nil }
        return parts.url
    }

    private static func httpsHost(_ parts: URLComponents) -> String? {
        guard parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return nil }
        return parts.host?.lowercased()
    }

    @MainActor
    func compileRules() async throws -> WKContentRuleList {
        var rules = [["trigger": ["url-filter": "."], "action": ["type": "block"]]]
        for prefix in ["^data:", "^blob:"] {
            rules.append(["trigger": ["url-filter": prefix], "action": ["type": "ignore-previous-rules"]])
        }
        for host in hosts.sorted() {
            let pattern = "^https://\(NSRegularExpression.escapedPattern(for: host))(:443)?/"
            rules.append(["trigger": ["url-filter": pattern], "action": ["type": "ignore-previous-rules"]])
        }
        let data = try JSONSerialization.data(withJSONObject: rules, options: .sortedKeys)
        let name = "PluginCraftRemoteWebV1-" + hosts.sorted().joined(separator: "-")
        guard let list = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: name, encodedContentRuleList: String(decoding: data, as: UTF8.self)
        ) else {
            throw RemoteWebError("The embedded page's web isolation could not initialize.")
        }
        return list
    }
}

@MainActor
private final class RemoteNavigation: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let policy: PanelRemoteWebPolicy
    private let update: (String, Int, String) -> Void

    init(policy: PanelRemoteWebPolicy, update: @escaping (String, Int, String) -> Void) {
        self.policy = policy
        self.update = update
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame != nil, (action.request.httpMethod ?? "GET") == "GET",
              let address = action.request.url?.absoluteString, policy.url(address) != nil else { return .cancel }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.canShowMIMEType, let address = response.response.url?.absoluteString,
              policy.url(address) != nil else {
            if response.isForMainFrame { update("loaderror", -1, "The web page could not be displayed.") }
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        update("loadstart", 0, "")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        update("loadstop", 0, "")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        update("loaderror", -1, "The embedded web page closed unexpectedly.")
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo) async -> [URL]? { nil }

    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                 initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    private func report(_ error: Error) {
        let error = error as NSError
        guard error.domain != NSURLErrorDomain || error.code != NSURLErrorCancelled else { return }
        update("loaderror", error.code, "The embedded web page could not be loaded.")
    }
}

private struct RemoteWebError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}
