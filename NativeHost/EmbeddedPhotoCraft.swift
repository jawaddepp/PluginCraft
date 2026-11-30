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
        guard !running, let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let windowNumber = window.windowNumber
        let picker = NSOpenPanel()
        picker.title = "Open Photoshop CCX"
        picker.message = "Choose an HTML UXP panel for the selected PhotoCraft pixel layer."
        picker.allowedContentTypes = [UTType(filenameExtension: "ccx") ?? .data]
        running = true
        guard picker.runModal() == .OK, let file = picker.url else { running = false; return }
        openPanel(file, in: windowNumber)
    }

    private func openPanel(_ file: URL, in windowNumber: Int, approvedReduction: ReducedFilterResolution? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let panel = try CCXPackage.loadPanel(file)
                let environment = ProcessInfo.processInfo.environment
                guard let port = environment["PLUGINCRAFT_HOST_PORT"].flatMap(UInt16.init),
                      let token = environment["PLUGINCRAFT_HOST_TOKEN_FILE"],
                      let exchange = environment["PLUGINCRAFT_HOST_EXCHANGE"] else {
                    throw HostConfigurationError()
                }
                let bridge = PhotoCraftBridge(port: port, tokenFile: URL(fileURLWithPath: token),
                                             workspace: URL(fileURLWithPath: exchange))
                let host = UXPPanelHost(panel: panel)
                let session = try bridge.prepareLayer(filterName: panel.name, maxPixels: UXPPanelHost.maxPixels,
                                                      approvedReduction: approvedReduction)
                try host.openEmbedded(input: session.input, output: session.output, editorWindowNumber: windowNumber,
                                      apply: { try session.apply() }) { [weak self] error in
                    self?.panelClosed(in: windowNumber, error: error)
                }
            } catch let resolution as ReducedFilterResolution {
                DispatchQueue.main.async { self.confirmReducedResolution(resolution, file: file, in: windowNumber) }
            } catch {
                DispatchQueue.main.async {
                    self.panelClosed(in: windowNumber, error: error)
                }
            }
        }
    }

    private func confirmReducedResolution(_ resolution: ReducedFilterResolution, file: URL, in windowNumber: Int) {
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
                self.openPanel(file, in: windowNumber, approvedReduction: resolution)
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
    let errorDescription: String? = "Open this build through the PhotoCraft with PluginCraft app bundle."
}
