import AppKit
import UniformTypeIdentifiers

private let photoCraftID = "ai.storyteller.photocraft"
private let port: UInt16 = 48277
private let archiveKey = "filterArchiveZIP"

private struct SetupError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private struct BridgeLocation {
    let workspace: URL
    let token: URL

    init() throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("PluginCraft", isDirectory: true)
        workspace = directory.appendingPathComponent("Exchange", isDirectory: true)
        token = directory.appendingPathComponent("control.token")
        for path in [directory, workspace] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }
}

@MainActor
private final class PluginCraftApp: NSObject, NSApplicationDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var busy = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        item.button?.title = "PluginCraft"
        item.button?.toolTip = "PluginCraft for PhotoCraft"
        let menu = NSMenu()
        for (title, action) in [
            ("Run Filter Archive…", #selector(applyFilter)),
            ("Inspect CCX…", #selector(inspectCCX)),
            ("Open PhotoCraft", #selector(openPhotoCraft)),
            ("Choose Filter Archive ZIP…", #selector(chooseArchive)),
            ("Quit PluginCraft", #selector(quit))
        ] {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            menu.addItem(entry)
        }
        item.menu = menu
    }

    @objc(runFilter:userData:error:)
    func runFilter(_ pasteboard: NSPasteboard, userData: String?,
                   error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        DispatchQueue.main.async { self.applyFilter() }
    }

    @objc private func chooseArchive() {
        _ = pickArchive()
    }

    @objc private func inspectCCX() {
        guard !busy else { return }
        let picker = NSOpenPanel()
        picker.title = "Inspect a CCX plugin"
        picker.message = "Choose a Photoshop plugin package to check its compatibility."
        picker.allowedContentTypes = [UTType(filenameExtension: "ccx") ?? .data]
        NSApp.activate(ignoringOtherApps: true)
        guard picker.runModal() == .OK, let archive = picker.url else { return }
        busy = true
        item.button?.title = "PluginCraft…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try CCXInspection(file: archive) }
            DispatchQueue.main.async {
                self.busy = false
                self.item.button?.title = "PluginCraft"
                switch result {
                case .success(let inspection): self.showInspection(inspection, from: archive)
                case .failure(let error): self.showError(error)
                }
            }
        }
    }

    private func showInspection(_ inspection: CCXInspection, from archive: URL) {
        let alert = NSAlert()
        alert.messageText = inspection.package.name
        alert.informativeText = inspection.summary
        let hasCompanion = inspection.route == .filterArchiveCompanion
        if hasCompanion { alert.addButton(withTitle: "Choose Companion ZIP…") }
        alert.addButton(withTitle: hasCompanion ? "Done" : "OK")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn && hasCompanion {
            _ = pickArchive(in: archive.deletingLastPathComponent())
        }
    }

    private func pickArchive(in directory: URL? = nil) -> URL? {
        let picker = NSOpenPanel()
        picker.title = "Choose your SesoHQ Filter Archive download"
        picker.message = "Select Filter-Archive-for-Affinity.zip from your purchase."
        picker.allowedContentTypes = [.zip]
        picker.directoryURL = directory
        NSApp.activate(ignoringOtherApps: true)
        guard picker.runModal() == .OK, let archive = picker.url else { return nil }
        UserDefaults.standard.set(archive.path, forKey: archiveKey)
        return archive
    }

    @objc private func openPhotoCraft() {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: photoCraftID)
        if let existing = running.first {
            existing.activate()
            let alert = NSAlert()
            alert.messageText = "PhotoCraft is already open"
            alert.informativeText = "If this session was opened through PluginCraft, it is ready. To enable PluginCraft on a regular session, save your work, quit PhotoCraft, and choose Open PhotoCraft here."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return
        }
        do {
            guard let host = NSWorkspace.shared.urlForApplication(withBundleIdentifier: photoCraftID) else {
                throw SetupError("Install PhotoCraft first, then open it from the PluginCraft menu.")
            }
            let location = try BridgeLocation()
            let config = NSWorkspace.OpenConfiguration()
            config.arguments = ["--control", String(port), "--control-token-file", location.token.path,
                                "--automation-read-root", location.workspace.path,
                                "--automation-write-root", location.workspace.path]
            NSWorkspace.shared.openApplication(at: host, configuration: config) { _, error in
                if let error { Task { @MainActor in self.showError(error) } }
            }
        } catch { showError(error) }
    }

    @objc private func applyFilter() {
        guard !busy else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: photoCraftID).count == 1 else {
            showError(SetupError("Open a single PhotoCraft session from PluginCraft before running a filter."))
            return
        }
        busy = true
        let configured = UserDefaults.standard.string(forKey: archiveKey).map { URL(fileURLWithPath: $0) }
        let readable = configured.flatMap { FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil }
        guard let archive = readable ?? pickArchive() else {
            busy = false
            return
        }
        item.button?.title = "PluginCraft…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                let location = try BridgeLocation()
                guard FileManager.default.isReadableFile(atPath: location.token.path) else {
                    throw SetupError("Open PhotoCraft from the PluginCraft menu to enable the local connection.")
                }
                let bridge = PhotoCraftBridge(port: port, tokenFile: location.token, workspace: location.workspace)
                let adapter = FilterArchiveAdapter(archive: archive)
                return try bridge.processLayer(filterName: "Filter Archive", filter: adapter.apply)
            }
            DispatchQueue.main.async {
                self.busy = false
                self.item.button?.title = "PluginCraft"
                if case .failure(let error) = result { self.showError(error) }
                else { NSRunningApplication.runningApplications(withBundleIdentifier: photoCraftID).first?.activate() }
            }
        }
    }

    @objc private func quit() {
        guard !busy else { return }
        NSApp.terminate(nil)
    }

    private func showError(_ error: Error) {
        let alert = NSAlert(error: error)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

@main
struct Main {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "--inspect-ccx" {
            do {
                guard CommandLine.arguments.count == 3 else {
                    throw SetupError("Usage: PluginCraft --inspect-ccx path/to/plugin.ccx")
                }
                let file = URL(fileURLWithPath: CommandLine.arguments[2])
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(CCXInspection(file: file))
                FileHandle.standardOutput.write(data + Data([10]))
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = PluginCraftApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
