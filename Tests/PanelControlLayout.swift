// Run from the repository root with swift Tests/PanelControlLayout.swift.
// Pass a directory to keep the narrow and wide WebKit snapshots.
import AppKit
import WebKit

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let config = WKWebViewConfiguration()
let scripts = config.userContentController
func inject(_ source: String) {
    scripts.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
}
inject("globalThis.pluginCraftConfig = {pluginID:'com.sesohq.everythingpack',pluginVersion:'1.1.1'}")
for name in ["presentation", "spectrum-controls", "spectrum-textfield"] {
    inject(try String(contentsOf: base.appendingPathComponent("PanelRuntime/\(name).js"), encoding: .utf8))
}
let html = try String(contentsOf: base.appendingPathComponent("Tests/Fixtures/PanelControls.html"), encoding: .utf8)
let output = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }

@MainActor
func run() async throws {
    for width in [240, 350, 460, 490, 540] {
        let frame = CGRect(x: 0, y: 0, width: width, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let web = WKWebView(frame: frame, configuration: config)
        window.contentView = web
        web.loadHTMLString(html, baseURL: nil)
        for _ in 0..<200 {
            if !web.isLoading { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let result = try await web.evaluateJavaScript("checkControls()")
        guard result as? String == "PASS" else { throw CocoaError(.validationMissingMandatoryProperty) }
        if let output {
            let image = try await web.takeSnapshot(configuration: nil)
            guard let data = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: output.appendingPathComponent("panel-controls-\(width).png"))
        }
        print("Passed WebKit panel control layout and interaction checks at \(width)px.")
    }
}
Task { @MainActor in
    do { try await run(); exit(0) } catch { print(error as NSError); exit(1) }
}
app.run()
