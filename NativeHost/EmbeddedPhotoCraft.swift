import AppKit
import UniformTypeIdentifiers

@_cdecl("plugin_craft_install")
public func installPluginCraft() {
    DispatchQueue.main.async { EmbeddedPhotoCraft.shared.register() }
}

@MainActor
private final class EmbeddedPhotoCraft: NSObject {
    static let shared = EmbeddedPhotoCraft()
    private var running = false
    private var timer: Timer?

    func register() {
        guard let path = ProcessInfo.processInfo.environment["PLUGINCRAFT_HOST_COMMAND_FILE"] else { return }
        let command = URL(fileURLWithPath: path)
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, NSApp.modalWindow == nil,
                      (try? FileManager.default.removeItem(at: command)) != nil else { return }
                self.openCCX()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func openCCX() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else { return }
        guard !running else {
            let alert = NSAlert()
            alert.messageText = "A PluginCraft panel is already open."
            alert.informativeText = "Use the PluginCraft dock on the right to expand it or close it before opening another panel."
            alert.beginSheetModal(for: window)
            return
        }
        let environment = ProcessInfo.processInfo.environment
        let portText = if let portFile = environment["PLUGINCRAFT_HOST_PORT_FILE"] {
            try? String(contentsOfFile: portFile, encoding: .utf8)
        } else {
            environment["PLUGINCRAFT_HOST_PORT"]
        }
        guard let port = portText.flatMap({ UInt16($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), port != 0,
              let token = environment["PLUGINCRAFT_HOST_TOKEN_FILE"],
              let exchange = environment["PLUGINCRAFT_HOST_EXCHANGE"] else {
            let alert = NSAlert(error: HostConfigurationError())
            alert.beginSheetModal(for: window)
            return
        }
        let bridge = PhotoCraftBridge(port: port, tokenFile: URL(fileURLWithPath: token),
                                     workspace: URL(fileURLWithPath: exchange))
        let windowNumber = window.windowNumber
        let picker = NSOpenPanel()
        picker.title = "Open Photoshop CCX"
        picker.message = "Choose an HTML UXP panel for the selected PhotoCraft pixel layer."
        picker.allowedContentTypes = [UTType(filenameExtension: "ccx") ?? .data]
        running = true
        guard picker.runModal() == .OK, let file = picker.url else { running = false; return }
        openPanel(file, bridge: bridge, in: windowNumber)
    }

    private func openPanel(_ file: URL, bridge: PhotoCraftBridge, in windowNumber: Int,
                           approvedReduction: ReducedFilterResolution? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let panel = try CCXPackage.loadPanel(file)
                let host = UXPPanelHost(panel: panel)
                let session = try bridge.prepareLayer(filterName: panel.name, maxPixels: UXPPanelHost.maxPixels,
                                                      approvedReduction: approvedReduction)
                try host.openEmbedded(input: session.input, output: session.output, resolution: session.resolution,
                                      document: .init(name: session.documentName, layerName: session.sourceName, zoom: session.sourceZoom),
                                      regionDescription: session.regionDescription,
                                      editorWindowNumber: windowNumber,
                                      apply: { try session.apply() }) { [weak self] error in
                    self?.panelClosed(in: windowNumber, error: error)
                }
            } catch let resolution as ReducedFilterResolution {
                DispatchQueue.main.async { self.confirmReducedResolution(resolution, file: file, bridge: bridge, in: windowNumber) }
            } catch {
                DispatchQueue.main.async {
                    self.panelClosed(in: windowNumber, error: error)
                }
            }
        }
    }

    private func confirmReducedResolution(_ resolution: ReducedFilterResolution, file: URL,
                                          bridge: PhotoCraftBridge, in windowNumber: Int) {
        guard let editor = NSApp.window(withWindowNumber: windowNumber) else {
            running = false
            return
        }
        let alert = NSAlert()
        alert.messageText = resolution.localizedDescription
        alert.informativeText = resolution.recoverySuggestion ?? ""
        alert.addButton(withTitle: "Open at Reduced Resolution")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: editor) { response in
            if response == .alertFirstButtonReturn {
                self.openPanel(file, bridge: bridge, in: windowNumber, approvedReduction: resolution)
            } else {
                self.running = false
            }
        }
    }

    private func panelClosed(in windowNumber: Int, error: Error?) {
        running = false
        if let error, let editor = NSApp.window(withWindowNumber: windowNumber) {
            NSAlert(error: error).beginSheetModal(for: editor)
        }
    }
}

private struct HostConfigurationError: LocalizedError {
    let errorDescription: String? = "PluginCraft needs PhotoCraft’s local control connection. Enable Allow agent control in PhotoCraft’s integration preferences, then quit and reopen PhotoCraft."
}
