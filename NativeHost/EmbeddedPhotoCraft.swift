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
                guard let self, !self.running, NSApp.modalWindow == nil,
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
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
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
                return try bridge.processLayer(filterName: panel.name, maxPixels: UXPPanelHost.maxPixels) { input, output in
                    try host.apply(input: input, output: output, editorWindowNumber: windowNumber)
                }
            }
            DispatchQueue.main.async {
                self.running = false
                if case .failure(let error) = result, let editor = NSApp.window(withWindowNumber: windowNumber) {
                    NSAlert(error: error).beginSheetModal(for: editor)
                }
            }
        }
    }
}

private struct HostConfigurationError: LocalizedError {
    let errorDescription: String? = "Open this build through the PhotoCraft with PluginCraft app bundle."
}
