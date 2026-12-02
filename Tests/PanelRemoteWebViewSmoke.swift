import AppKit
import WebKit

@main
@MainActor
struct RemoteWebViewSmoke {
    private static let package = "com.sesohq.everythingpack"
    private static let address = "https://sesohq.com/pages/learn"
    private static let permissions: [String: JSONValue] = [
        "webview": .object([
            "allow": .string("yes"),
            "domains": .array(["https://sesohq.com", "https://www.sesohq.com", "https://cdn.shopify.com",
                               "https://*.sesohq.com", "https://arbitrary.example"].map(JSONValue.string))
        ])
    ]

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            do {
                try await run(live: CommandLine.arguments.contains("--public-inspo"))
                exit(0)
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        app.run()
    }

    private static func run(live: Bool) async throws {
        let policy = PanelRemoteWebPolicy(packageID: package, permissions: permissions)
        guard policy.url(address) != nil, policy.url("https://www.sesohq.com:443/pages/learn") != nil,
              policy.hosts == ["sesohq.com", "www.sesohq.com", "cdn.shopify.com"],
              PanelRemoteWebPolicy(packageID: "another.package", permissions: permissions).url(address) == nil,
              PanelRemoteWebPolicy(packageID: package, permissions: [:]).url(address) == nil else {
            throw TestFailure("Manifest webview domains were not honored.")
        }
        for denied in ["http://sesohq.com", "https://sesohq.com:8443", "https://sesohq.com@other.example",
                       "https://sesohq.com.evil.example", "https://store.sesohq.com",
                       "https://arbitrary.example", "file:///tmp/preview.html"] {
            guard policy.url(denied) == nil else { throw TestFailure("The host accepted an unapproved target.") }
        }
        _ = try await policy.compileRules()

        let frame = CGRect(x: 0, y: 0, width: 350, height: 380)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let recorder = Recorder()
        let scripts = config.userContentController
        scripts.addScriptMessageHandler(recorder, contentWorld: .page, name: "pluginCraft")
        let shim = """
            window.pluginCraftJob = {
                permissions: {webview: {allow:'yes'}},
                request: (op, params) => webkit.messageHandlers.pluginCraft.postMessage({op, params})
            };
            """
        let source = try String(contentsOfFile: "PanelRuntime/remote-webview.js", encoding: .utf8)
        scripts.addUserScript(WKUserScript(source: shim + "\n" + source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let host = WKWebView(frame: frame, configuration: config)
        window.contentView?.addSubview(host)
        let remote = PanelRemoteWebViews(parent: host, packageID: package, permissions: permissions)
        remote.setVisible(true)
        if live { recorder.remote = remote }

        host.loadHTMLString("""
            <!doctype html>
            <meta charset="utf-8">
            <style>
                body { margin: 0 }
                main { margin: 60px 20px 0; width: 260px; height: 160px; overflow: auto; }
                webview { height: 500px; border-radius: 14px 24px 8px 0; }
            </style>
            <main></main>
            <script>
                const events = [];
                const pane = document.createElement('webview');
                pane.src = '\(address)';
                pane.setAttribute('width','100%');
                pane.setAttribute('height','100%');
                for (const type of ['loadstart','loadstop','loaderror']) {
                    pane.addEventListener(type,event => events.push([type,event.url]));
                }
                document.querySelector('main').append(pane);
            </script>
            """, baseURL: nil)
        do {
            try await wait("No layout arrived for the authored webview.") { recorder.last("show") != nil }
        } catch {
            let details = try await host.evaluateJavaScript("""
                JSON.stringify({shim:typeof pluginCraftRemoteWebViewEvent, viewport:[innerWidth,innerHeight],
                    element:document.querySelector('webview')?.getBoundingClientRect(),
                    hit:document.elementFromPoint(150,120)?.localName, children:pane.childNodes.length})
                """)
            throw TestFailure("\(error.localizedDescription) \(details ?? "")")
        }
        let contentWidth = try await host.evaluateJavaScript("document.querySelector('main').clientWidth") as? Double
        guard let contentWidth, let first = recorder.last("show"), let id = first["id"] as? String,
              first["url"] as? String == address,
              first["x"] as? Double == 20, first["y"] as? Double == 60,
              first["width"] as? Double == contentWidth, first["height"] as? Double == 500,
              first["clipHeight"] as? Double == 160,
              first["corners"] as? [Double] == [14, 14, 24, 24, 8, 8, 0, 0] else {
            throw TestFailure("The webview did not respect its authored dimensions and scroll clipping: \(recorder.last("show") ?? [:])")
        }

        var retainedChild: WKWebView?
        if live {
            try await wait("The public Inspo page did not finish loading.", retries: 400) {
                window.contentView?.subviews.contains {
                    $0 !== host && !$0.isHidden && $0.subviews.first is WKWebView
                } == true
            }
            guard let container = window.contentView?.subviews.first(where: { $0 !== host && !$0.isHidden }),
                  let nested = container.subviews.first as? WKWebView,
                  container.frame.width == contentWidth, container.frame.height == 160,
                  container.layer?.mask is CAShapeLayer else {
                throw TestFailure("The public page did not render in the clipped dock surface.")
            }
            let result = try await nested.evaluateJavaScript("""
                ({
                    visible: document.body.innerText.trim().length > 0,
                    bridged: Boolean(window.webkit?.messageHandlers?.pluginCraft),
                    scrollable: document.documentElement.scrollHeight > window.innerHeight
                })
                """) as? [String: Bool]
            guard result?["visible"] == true, result?["bridged"] == false, !nested.configuration.websiteDataStore.isPersistent else {
                throw TestFailure("The loaded page had no visible content or was exposed to the local panel bridge.")
            }
            try await wait("The live Inspo artwork did not decode.", retries: 150) {
                let loaded = try await nested.evaluateJavaScript(
                    "[...document.images].filter(image => image.naturalWidth > 100).length"
                ) as? Int
                return (loaded ?? 0) >= 2
            }
            let innerScroll = try await nested.evaluateJavaScript("window.scrollTo(0, 80); window.scrollY")
            guard result?["scrollable"] == true, (innerScroll as? Double ?? 0) > 0 else {
                throw TestFailure("The public page did not scroll inside the isolated viewport.")
            }
            remote.setVisible(false)
            guard container.isHidden else { throw TestFailure("Collapsing the dock did not hide the embedded page.") }
            remote.setVisible(true)
            guard !container.isHidden else { throw TestFailure("Expanding the dock did not restore the embedded page.") }
            retainedChild = nested
            print("The public SesoHQ Inspo page rendered artwork and scrolled inside the isolated view.")
        } else {
            _ = try await host.evaluateJavaScript("""
                pluginCraftRemoteWebViewEvent('\(id)',pane.src,'loadstop',0,'')
                """)
            let result = try await host.evaluateJavaScript("events[0][0] === 'loadstop' && events[0][1] === pane.src")
            guard result as? Bool == true else { throw TestFailure("The plug-in missed its webview lifecycle event.") }
        }
        // An offscreen WebKit view can defer scroll events until its next paint.
        _ = try await host.evaluateJavaScript("""
            const scroller = document.querySelector('main');
            scroller.scrollTop = 40;
            scroller.dispatchEvent(new Event('scroll'));
            null
            """)
        try await wait("Scrolling did not move the embedded viewport.") { recorder.last("show")?["y"] as? Double == 20 }
        _ = try await host.evaluateJavaScript("document.querySelector('main').hidden=true; null")
        try await wait("Hiding authored content did not hide the embedded page.") { recorder.last("hide")?["id"] as? String == id }
        _ = try await host.evaluateJavaScript("pane.remove(); null")
        try await wait("Removing the element did not clear the embedded page.") { recorder.last("remove")?["id"] as? String == id }
        _ = try await host.evaluateJavaScript("""
            document.querySelector('main').hidden = false;
            document.querySelector('main').append(pane);
            null
            """)
        try await wait("Reopening the tab did not reattach the embedded viewport.") {
            recorder.last("show")?["id"] as? String != id
        }
        if let retainedChild {
            guard retainedChild.superview?.isHidden == false,
                  let scrolled = try await retainedChild.evaluateJavaScript("window.scrollY") as? Double, scrolled > 0 else {
                throw TestFailure("Reopening the same tab lost its loaded page or scroll position.")
            }
        }
        window.setContentSize(CGSize(width: 503, height: 310))
        host.frame = CGRect(x: 0, y: 0, width: 503, height: 310)
        host.pageZoom = 0.83
        try await wait("The resized viewport did not report its fractional zoom and height.") {
            guard let state = recorder.last("show"), let width = state["viewportWidth"] as? Double,
                  let height = state["viewportHeight"] as? Double else { return false }
            return abs(503 / width - 0.83) < 0.0001 && abs(310 / height - 0.83) < 0.0001
        }
        if let retainedChild, abs(retainedChild.pageZoom - 0.83) > 0.005 {
            throw TestFailure("The remote view rendered at a different zoom than its HTML slot.")
        }
        remote.reset()
        print("Embedded webview permission, layout, scrolling, hiding, and teardown passed.")
    }

    private static func wait(_ message: String, retries: Int = 80, _ passed: () async throws -> Bool) async throws {
        for _ in 0..<retries {
            if try await passed() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw TestFailure(message)
    }
}

@MainActor
private final class Recorder: NSObject, WKScriptMessageHandlerWithReply {
    var remote: PanelRemoteWebViews?
    private var commands: [[String: Any]] = []

    func last(_ name: String) -> [String: Any]? {
        commands.last { $0["command"] as? String == name }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], body["op"] as? String == "remoteWebView",
              let params = body["params"] as? [String: Any] else {
            replyHandler(nil, "Invalid test message.")
            return
        }
        commands.append(params)
        do {
            replyHandler(try remote?.handle(params) ?? true, nil)
        } catch {
            replyHandler(nil, error.localizedDescription)
        }
    }
}

private struct TestFailure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}
