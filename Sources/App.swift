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
            ("Run CCX Command…", #selector(chooseCCXCommand)),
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

    @objc(runCCX:userData:error:)
    func runCCX(_ pasteboard: NSPasteboard, userData: String?,
                error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        DispatchQueue.main.async { self.chooseCCXCommand() }
    }

    @objc private func chooseArchive() {
        _ = pickArchive()
    }

    @objc private func inspectCCX() {
        guard !busy else { return }
        guard let archive = pickCCX(title: "Inspect a CCX plugin",
                                   message: "Choose a Photoshop plugin package to check its compatibility.") else { return }
        loadInspection(archive) { self.showInspection($0, from: archive) }
    }

    @objc private func chooseCCXCommand() {
        guard !busy, checkPhotoCraftSession() else { return }
        guard let archive = pickCCX(title: "Run a CCX command",
                                   message: "Choose a CCX package with a JavaScript command for the selected PhotoCraft layer.") else { return }
        loadInspection(archive) { self.runCCXCommand($0, from: archive) }
    }

    private func pickCCX(title: String, message: String) -> URL? {
        let picker = NSOpenPanel()
        picker.title = title
        picker.message = message
        picker.allowedContentTypes = [UTType(filenameExtension: "ccx") ?? .data]
        NSApp.activate(ignoringOtherApps: true)
        return picker.runModal() == .OK ? picker.url : nil
    }

    private func loadInspection(_ archive: URL, onSuccess: @escaping @MainActor (CCXInspection) -> Void) {
        busy = true
        item.button?.title = "PluginCraft…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try CCXInspection(file: archive) }
            DispatchQueue.main.async {
                self.busy = false
                self.item.button?.title = "PluginCraft"
                switch result {
                case .success(let inspection): onSuccess(inspection)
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
        let hasCommand = inspection.route == .directCommand
        if hasCompanion { alert.addButton(withTitle: "Choose Companion ZIP…") }
        if hasCommand { alert.addButton(withTitle: "Run Command…") }
        alert.addButton(withTitle: (hasCompanion || hasCommand) ? "Done" : "OK")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if hasCompanion { _ = pickArchive(in: archive.deletingLastPathComponent()) }
        if hasCommand { runCCXCommand(inspection, from: archive) }
    }

    private func runCCXCommand(_ inspection: CCXInspection, from archive: URL) {
        guard inspection.route == .directCommand else {
            showError(SetupError(inspection.route.explanation))
            return
        }
        guard checkPhotoCraftSession() else { return }
        let commands = inspection.package.entrypoints.filter { $0.type == "command" }
        guard let command = selectCommand(commands, packageName: inspection.package.name) else { return }
        let name = "\(inspection.package.name) — \(command.label)"
        let packageID = inspection.package.id
        let version = inspection.package.version
        let commandID = command.id
        performFilter(named: name, maxPixels: UXPPixels.maxPixelCount) { input, output in
            let loaded = try CCXPackage.loadCommand(archive, id: commandID)
            guard loaded.package.id == packageID, loaded.package.version == version else {
                throw SetupError("The CCX changed while it was selected. Choose it again.")
            }
            return try UXPHost().apply(script: loaded.script, command: loaded.command.id, input: input, output: output)
        }
    }

    private func selectCommand(_ commands: [CCXPackage.Entrypoint], packageName: String) -> CCXPackage.Entrypoint? {
        guard commands.count > 1 else { return commands.first }
        let choices = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        choices.addItems(withTitles: commands.map { String($0.label.prefix(80)) })
        choices.setAccessibilityLabel("CCX command")
        let alert = NSAlert()
        alert.messageText = packageName
        alert.informativeText = "Choose a command for the selected PhotoCraft layer."
        alert.accessoryView = choices
        alert.addButton(withTitle: "Run Command")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, commands.indices.contains(choices.indexOfSelectedItem) else {
            return nil
        }
        return commands[choices.indexOfSelectedItem]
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
        guard !busy, checkPhotoCraftSession() else { return }
        let configured = UserDefaults.standard.string(forKey: archiveKey).map { URL(fileURLWithPath: $0) }
        let readable = configured.flatMap { FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil }
        guard let archive = readable ?? pickArchive() else { return }
        performFilter(named: "Filter Archive", apply: FilterArchiveAdapter(archive: archive).apply)
    }

    private func checkPhotoCraftSession() -> Bool {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: photoCraftID).count == 1 else {
            showError(SetupError("Open a single PhotoCraft session from PluginCraft before running a filter."))
            return false
        }
        return true
    }

    private func performFilter(named name: String, maxPixels: Int? = nil,
                               apply: @escaping @Sendable (URL, URL) throws -> Bool) {
        busy = true
        item.button?.title = "PluginCraft…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                let location = try BridgeLocation()
                guard FileManager.default.isReadableFile(atPath: location.token.path) else {
                    throw SetupError("Open PhotoCraft from the PluginCraft menu to enable the local connection.")
                }
                let bridge = PhotoCraftBridge(port: port, tokenFile: location.token, workspace: location.workspace)
                return try bridge.processLayer(filterName: name, maxPixels: maxPixels, filter: apply)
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
        let arguments = Array(CommandLine.arguments.dropFirst())
        if let command = arguments.first, ["--inspect-ccx", "--run-ccx"].contains(command) {
            do {
                if command == "--inspect-ccx" {
                    guard arguments.count == 2 else {
                        throw SetupError("Usage: PluginCraft --inspect-ccx path/to/plugin.ccx")
                    }
                    let file = URL(fileURLWithPath: arguments[1])
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    try FileHandle.standardOutput.write(contentsOf: encoder.encode(CCXInspection(file: file)) + Data([10]))
                } else {
                    guard (4...5).contains(arguments.count) else {
                        throw SetupError("Usage: PluginCraft --run-ccx package.ccx input.png output.png [command-id]")
                    }
                    let file = URL(fileURLWithPath: arguments[1])
                    let id = arguments.count == 5 ? arguments[4] : nil
                    let loaded = try CCXPackage.loadCommand(file, id: id)
                    let input = URL(fileURLWithPath: arguments[2])
                    let output = URL(fileURLWithPath: arguments[3])
                    _ = try UXPHost().apply(script: loaded.script, command: loaded.command.id, input: input, output: output)
                }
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
