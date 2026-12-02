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

    private enum Selection: Sendable {
        case saved(SavedCCXLibrary.Entry)
        case picked(URL)
    }

    func register() {
        guard let path = ProcessInfo.processInfo.environment["PLUGINCRAFT_HOST_COMMAND_FILE"] else { return }
        let command = URL(fileURLWithPath: path)
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, NSApp.modalWindow == nil,
                      (try? FileManager.default.removeItem(at: command)) != nil else { return }
                await self.openCCX()
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func openCCX() async {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else { return }
        guard !running else {
            let alert = NSAlert()
            alert.messageText = "A PluginCraft panel is already open."
            alert.informativeText = "Use the PluginCraft dock on the right to expand it or close it before opening another panel."
            await alert.beginSheetModal(for: window)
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
            await alert.beginSheetModal(for: window)
            return
        }
        let bridge = PhotoCraftBridge(port: port, tokenFile: URL(fileURLWithPath: token),
                                     workspace: URL(fileURLWithPath: exchange))
        let windowNumber = window.windowNumber
        let library = SavedCCXLibrary.current()
        running = true
        do {
            guard let selection = try await chooseCCX(in: library) else { running = false; return }
            let panel = try await Task.detached(priority: .userInitiated) {
                switch selection {
                case .saved(let entry): try library.load(entry)
                case .picked(let url): try CCXPackage.loadPanel(url)
                }
            }.value
            openPanel(panel, selection: selection, library: library, bridge: bridge, in: windowNumber)
        } catch {
            panelClosed(in: windowNumber, error: error)
        }
    }

    private func chooseCCX(in library: SavedCCXLibrary) async throws -> Selection? {
        var saved = try await Task.detached(priority: .userInitiated) { try library.entries() }.value
        if saved.isEmpty { return browseForCCX() }
        while true {
            switch SavedCCXPicker.choose(from: saved) {
            case .open(let entry):
                return .saved(entry)
            case .browse:
                if let selection = browseForCCX() { return selection }
            case .remove(let entry):
                let confirmation = NSAlert()
                confirmation.messageText = "Remove \(entry.name)?"
                confirmation.informativeText = "This removes the saved copy from PhotoCraft."
                confirmation.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                confirmation.addButton(withTitle: "Remove").hasDestructiveAction = true
                if confirmation.runModal() == .alertSecondButtonReturn {
                    saved = try await Task.detached(priority: .userInitiated) {
                        try library.remove(entry)
                        return try library.entries()
                    }.value
                    if saved.isEmpty { return nil }
                }
            case .cancel:
                return nil
            }
        }
    }

    private func browseForCCX() -> Selection? {
        let picker = NSOpenPanel()
        picker.title = "Open Photoshop CCX"
        picker.message = "Choose an HTML UXP panel for the active PhotoCraft document."
        picker.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        picker.allowedContentTypes = [UTType(filenameExtension: "ccx") ?? .data]
        guard picker.runModal() == .OK, let file = picker.url else { return nil }
        return .picked(file)
    }

    private func openPanel(_ panel: CCXPackage.Panel, selection: Selection, library: SavedCCXLibrary, bridge: PhotoCraftBridge, in windowNumber: Int,
                           approvedReduction: ReducedFilterResolution? = nil) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let host = UXPPanelHost(panel: panel)
                let session = try bridge.prepareLayer(filterName: panel.name, maxPixels: UXPPanelHost.maxPixels,
                                                      approvedReduction: approvedReduction, allowsEditable: true,
                                                      allowsCompositePreview: true)
                try host.openEmbedded(session: session, editorWindowNumber: windowNumber) { [weak self] error in
                    self?.panelClosed(in: windowNumber, error: error)
                }
                if case .picked(let url) = selection {
                    do {
                        try library.save(url, panel: panel)
                    } catch {
                        DispatchQueue.main.async {
                            guard let window = NSApp.window(withWindowNumber: windowNumber), window.attachedSheet == nil else { return }
                            let alert = NSAlert(error: error)
                            alert.messageText = "The plug-in could not be saved."
                            alert.beginSheetModal(for: window)
                        }
                    }
                }
            } catch let resolution as ReducedFilterResolution {
                DispatchQueue.main.async {
                    self.confirmReducedResolution(resolution, panel: panel, selection: selection, library: library, bridge: bridge, in: windowNumber)
                }
            } catch {
                DispatchQueue.main.async {
                    self.panelClosed(in: windowNumber, error: error)
                }
            }
        }
    }

    private func confirmReducedResolution(_ resolution: ReducedFilterResolution, panel: CCXPackage.Panel, selection: Selection,
                                          library: SavedCCXLibrary, bridge: PhotoCraftBridge, in windowNumber: Int) {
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
                self.openPanel(panel, selection: selection, library: library, bridge: bridge, in: windowNumber, approvedReduction: resolution)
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
