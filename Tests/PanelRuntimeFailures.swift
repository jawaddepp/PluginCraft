import AppKit
import WebKit

// Our own offscreen panel and synthetic callback failures. This compiles the production notice
// state from UXPPanelHost.swift and loads only our SDK/presentation scripts, with no CCX or network.
@main
@MainActor
struct PanelRuntimeFailures {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    static func main() {
        if CommandLine.arguments.contains("--policy-only") {
            do { try verifyPolicy(); print("Operation notice and cancellation policies passed headless."); exit(0) }
            catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1) }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            do {
                try verifyPolicy()
                try await verifyWebKit()
                print("SDK callback notices, first native cause, stale owners and recovery passed offscreen.")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }

    private static func verifyPolicy() throws {
        var state = PanelActionNoticeState()
        try check(try state.receive(["transaction": 1, "phase": "failed", "message": "unowned"]) == .ignore,
                  "An unowned failure was accepted.")
        try check(try state.receive(["transaction": 1, "phase": "begin"]) == .clear, "A new owner did not begin.")
        try check(state.nativeFailure("Own first native cause") == "Own first native cause", "The native cause was lost.")
        try check(state.nativeFailure("Own native wrapper") == "Own first native cause", "A native wrapper replaced the cause.")
        try check(try state.receive(["transaction": 1, "phase": "failed", "message": "Own SDK wrapper"]) == .ignore,
                  "The SDK wrapper replaced a native failure.")
        try check(try state.receive(["transaction": 2, "phase": "begin"]) == .clear, "Recovery did not clear the previous notice.")
        for phase in ["begin", "succeeded", "failed"] {
            var report: [String: Any] = ["transaction": 1, "phase": phase]
            if phase == "failed" { report["message"] = "late" }
            try check(try state.receive(report) == .ignore, "A stale owner changed the current notice.")
        }
        try check(try state.receive(["transaction": 2, "phase": "failed", "message": "Own current SDK failure"]) == .show("Own current SDK failure"),
                  "A current SDK failure was not shown.")
        try check(try state.receive(["transaction": 2, "phase": "succeeded"]) == .ignore, "A completed failed owner cleared its notice.")
        try check(try state.receive(["transaction": 3, "phase": "begin"]) == .clear, "A newer owner could not recover.")
        try check(try state.receive(["transaction": 3, "phase": "succeeded"]) == .clear, "Success did not clear the notice.")
        try check(try state.receive(["transaction": 4, "phase": "begin"]) == .clear, "Cancellation owner did not begin.")
        try check(try state.receive(["transaction": 3, "phase": "cancelled", "reason": "historyChanged"]) == .ignore,
                  "An old cancellation changed the current notice.")
        try check(try state.receive(["transaction": 4, "phase": "cancelled", "reason": "historyChanged"])
                    == .status("PhotoCraft history was restored. Choose the preset again."),
                  "A restored history was reported as an Apply failure.")
        try check(try state.receive(["transaction": 4, "phase": "failed", "message": "late"]) == .ignore,
                  "A wrapper replaced an ended cancellation.")
        try check(try state.receive(["transaction": 5, "phase": "begin"]) == .clear, "Recovery after cancellation failed.")
        try check(try state.receive(["transaction": 5, "phase": "cancelled", "reason": "userCancelled"]) == .clear,
                  "Cancelling a picker showed a failure.")
        try check(try state.receive(["transaction": 6, "phase": "begin"]) == .clear, "Native failure owner did not begin.")
        _ = state.nativeFailure("Own cause before cancel")
        try check(try state.receive(["transaction": 6, "phase": "cancelled", "reason": "userCancelled"]) == .ignore,
                  "Cancellation erased a native failure.")
        let invalid: [[String: Any]] = [
            ["transaction": true, "phase": "begin"], ["transaction": 0, "phase": "begin"],
            ["transaction": 4.5, "phase": "begin"], ["transaction": 4, "phase": "unknown"],
            ["transaction": 4, "phase": "begin", "message": "unexpected"],
            ["transaction": 4, "phase": "failed", "message": ""],
            ["transaction": 4, "phase": "failed", "message": String(repeating: "x", count: 481)],
            ["transaction": 4, "phase": "begin", "extra": true],
            ["transaction": 7, "phase": "cancelled", "reason": "unknown"],
            ["transaction": 7, "phase": "cancelled", "reason": "historyChanged", "message": "untrusted"],
            ["transaction": 7, "phase": "failed", "reason": "historyChanged", "message": "untrusted"]
        ]
        for report in invalid {
            do { _ = try state.receive(report) }
            catch { continue }
            throw Failure("A malformed or oversized notice was accepted.")
        }
        try check(try state.receive(["transaction": 7, "phase": "begin"]) == .clear,
                  "Rejected input changed the notice owner.")
    }

    private final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
        var state = PanelActionNoticeState()

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor (Any?, String?) -> Void) {
            guard let body = message.body as? [String: Any], let operation = body["operation"] as? String,
                  let parameters = body["params"] as? [String: Any] else {
                replyHandler(nil, "Invalid own test request."); return
            }
            do {
                let update: PanelActionNoticeState.Update
                if operation == "actionRuntime" { update = try state.receive(parameters) }
                else if operation == "ownNativeFailure" { update = .show(state.nativeFailure("Own first native cause")) }
                else { throw Failure("Unexpected own test request.") }
                Task {
                    do {
                        switch update {
                        case .ignore: break
                        case .clear:
                            _ = try await message.webView?.callAsyncJavaScript("pluginCraftClearActionError()", arguments: [:], in: nil, contentWorld: .page)
                        case .show(let reason):
                            _ = try await message.webView?.callAsyncJavaScript("pluginCraftShowActionError('Own panel could not finish Apply', reason)",
                                arguments: ["reason": reason], in: nil, contentWorld: .page)
                        case .status(let reason):
                            _ = try await message.webView?.callAsyncJavaScript("pluginCraftShowActionStatus(reason)",
                                arguments: ["reason": reason], in: nil, contentWorld: .page)
                        }
                        replyHandler(true, nil)
                    } catch { replyHandler(nil, error.localizedDescription) }
                }
            } catch { replyHandler(nil, error.localizedDescription) }
        }
    }

    private static func verifyWebKit() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let bridge = Bridge()
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: "pluginCraft")
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let settings = "globalThis.pluginCraftConfig={width:2,height:2,persistentApply:true,pluginID:'org.plugincraft.own-failure-test'};"
        config.userContentController.addUserScript(WKUserScript(source: settings, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        for file in ["bootstrap.js", "photoshop.js", "presentation.js"] {
            let source = try String(contentsOf: root.appendingPathComponent("PanelRuntime/\(file)"), encoding: .utf8)
            config.userContentController.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 350, height: 300), configuration: config)
        web.loadHTMLString("<!doctype html><body></body>", baseURL: nil)
        for _ in 0..<200 {
            if !web.isLoading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let script = """
            const {core} = pluginCraftPhotoshop;
            const check=(ok,reason)=>{if(!ok)throw Error(reason)};
            let displayed=null;
            const show=pluginCraftShowActionError, clear=pluginCraftClearActionError;
            pluginCraftShowActionError=(title,reason)=>{displayed=reason;show(title,reason)};
            pluginCraftClearActionError=()=>{displayed=null;clear()};
            const visible=()=>{const node=document.body.lastElementChild;return node&&node.getBoundingClientRect().height>0};
            await core.executeAsModal(()=>{throw Error('Own ignored SDK callback failure')}).catch(()=>{});
            check(displayed==='Own ignored SDK callback failure'&&visible(),'The ignored SDK failure did not produce the panel notice');
            await core.executeAsModal(async()=>{});
            check(displayed===null&&document.body.children.length===0,'The next success did not remove the notice');
            await pluginCraftJob.request('actionRuntime',{transaction:1,phase:'failed',message:'Own late error'});
            check(displayed===null,'A stale failure returned after success');
            await core.executeAsModal(async()=>{
                await pluginCraftJob.request('ownNativeFailure',{});
                throw Error('Own generic SDK wrapper');
            }).catch(()=>{});
            check(displayed==='Own first native cause'&&visible(),'The SDK wrapper replaced the native reason');
            await pluginCraftJob.request('actionRuntime',{transaction:2,phase:'succeeded'});
            check(displayed==='Own first native cause','An old success cleared the current reason');
            await core.executeAsModal(async()=>{});
            check(displayed===null&&document.body.children.length===0,'The retry did not clear the reason');
            return true;
            """
        let result = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
        try check(result as? Bool == true, "The offscreen runtime notice fixture did not finish.")
        config.userContentController.removeScriptMessageHandler(forName: "pluginCraft")
        web.loadHTMLString("", baseURL: nil)
    }
}
