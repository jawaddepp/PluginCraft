import AppKit
import CryptoKit
import Darwin
import UniformTypeIdentifiers

private struct PatchFailure: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

private struct PatchManifest: Decodable, Sendable {
    let formatVersion: Int
    let stockVersion: String
    let stockExecutableSHA256: String
    let patchedExecutableSHA256: String
    let architecture: String
}

private struct InPlacePatch: Sendable {
    private static let bundleID = "ai.storyteller.photocraft"
    private static let marker = "PluginCraftInPlacePatch"
    private static let originalRequirement =
        #"=anchor apple generic and identifier "ai.storyteller.photocraft" and certificate leaf[subject.OU] = "DJ6XS33FX8""#
    private let resources: URL
    private let manifest: PatchManifest
    let app: URL

    init(app: URL, resources: URL) throws {
        self.app = app.resolvingSymlinksInPath().standardizedFileURL
        self.resources = resources
        manifest = try JSONDecoder().decode(PatchManifest.self, from: Data(contentsOf: resources.appendingPathComponent("PatchManifest.json")))
        guard manifest.formatVersion == 1, manifest.architecture == "arm64" else {
            throw PatchFailure("This PluginCraft patch package is unsupported.")
        }
    }

    var backupFolder: URL {
        app.deletingLastPathComponent().appendingPathComponent(".\(app.lastPathComponent).plugincraft-backup")
    }

    private var backupApp: URL { backupFolder.appendingPathComponent(app.lastPathComponent) }

    func isPatched() throws -> Bool {
        let activeInfo = try info(at: app)
        guard activeInfo["CFBundleIdentifier"] as? String == Self.bundleID else {
            throw PatchFailure("Choose the official PhotoCraft.app.")
        }
        return activeInfo[Self.marker] as? Int == 1
    }

    func apply() throws {
        try requireWritableDestination()
        try validateOriginal(app)

        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: backupFolder.path) else {
            throw PatchFailure("A PluginCraft backup already exists beside this app. Keep the backup and use Restore if this copy is patched.")
        }
        try fileManager.createDirectory(at: backupFolder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var swapped = false
        defer { if !swapped { try? fileManager.removeItem(at: backupFolder) } }
        try run("/usr/bin/ditto", [app.path, backupApp.path])
        try validateOriginal(backupApp)

        let executable = executable(at: backupApp)
        let newExecutable = executable.deletingLastPathComponent().appendingPathComponent("PhotoCraft-patched")
        try run("/usr/bin/bspatch", [executable.path, newExecutable.path, resources.appendingPathComponent("PhotoCraft.bsdiff").path])
        guard try sha256(newExecutable) == manifest.patchedExecutableSHA256 else {
            throw PatchFailure("The patched executable failed verification.")
        }
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newExecutable.path)
        try fileManager.removeItem(at: executable)
        try fileManager.moveItem(at: newExecutable, to: executable)

        let frameworks = backupApp.appendingPathComponent("Contents/Frameworks")
        try fileManager.createDirectory(at: frameworks, withIntermediateDirectories: true)
        let library = frameworks.appendingPathComponent("libPluginCraftHost.dylib")
        let bundleResources = backupApp.appendingPathComponent("Contents/Resources")
        try copyResource("libPluginCraftHost.dylib", to: library)
        try copyResource("PanelRuntime", to: bundleResources.appendingPathComponent("PanelRuntime"))
        try copyResource("LICENSE-PluginCraft", to: bundleResources.appendingPathComponent("LICENSE-PluginCraft"))
        let launcher = executable.deletingLastPathComponent().appendingPathComponent("PluginCraftLaunch")
        try copyResource("PluginCraftLaunch", to: launcher)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
        var editedInfo = try info(at: backupApp)
        editedInfo["CFBundleExecutable"] = "PluginCraftLaunch"
        editedInfo["LSMinimumSystemVersion"] = "13.0"
        editedInfo[Self.marker] = 1
        let serialized = try PropertyListSerialization.data(fromPropertyList: editedInfo, format: .xml, options: 0)
        try serialized.write(to: backupApp.appendingPathComponent("Contents/Info.plist"), options: .atomic)

        for component in [library, executable, backupApp] {
            try run("/usr/bin/codesign", ["--force", "--sign", "-", component.path])
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", backupApp.path])
        try validateOriginal(app)
        try exchange()
        swapped = true
    }

    func restore() throws {
        try requireWritableDestination()
        guard try isPatched(), FileManager.default.fileExists(atPath: backupApp.path) else {
            throw PatchFailure("The original PhotoCraft backup for this copy is unavailable.")
        }
        try validateOriginal(backupApp)
        try exchange()
        // The original bundle is active after the exchange. The remaining copy is the patch.
        try? FileManager.default.removeItem(at: backupFolder)
    }

    func checkNotRunning() throws {
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == app.path && !$0.isTerminated
        }
        guard !running else { throw PatchFailure("Save your work and quit PhotoCraft before continuing.") }
    }

    private func exchange() throws {
        try checkNotRunning()
        let result = app.withUnsafeFileSystemRepresentation { target in
            backupApp.withUnsafeFileSystemRepresentation { backup in
                renameatx_np(AT_FDCWD, target, AT_FDCWD, backup, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func requireWritableDestination() throws {
        try checkNotRunning()
        guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            throw PatchFailure("The folder containing PhotoCraft is read-only for this account. Choose a PhotoCraft copy in a folder you can write to.")
        }
    }

    private func executable(at bundle: URL) -> URL { bundle.appendingPathComponent("Contents/MacOS/PhotoCraft") }

    private func validateOriginal(_ bundle: URL) throws {
        let originalInfo = try info(at: bundle)
        guard originalInfo["CFBundleIdentifier"] as? String == Self.bundleID,
              originalInfo["CFBundleShortVersionString"] as? String == manifest.stockVersion,
              originalInfo["CFBundleExecutable"] as? String == "PhotoCraft",
              originalInfo[Self.marker] == nil,
              try sha256(executable(at: bundle)) == manifest.stockExecutableSHA256 else {
            throw PatchFailure("This patch supports the exact official PhotoCraft \(manifest.stockVersion) macOS build.")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R", Self.originalRequirement, bundle.path])
    }

    private func info(at bundle: URL) throws -> [String: Any] {
        let bytes = try Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        guard let result = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
            throw PatchFailure("This app has an unreadable Info.plist.")
        }
        return result
    }

    private func copyResource(_ name: String, to destination: URL) throws {
        try FileManager.default.copyItem(at: resources.appendingPathComponent(name), to: destination)
    }

    private func sha256(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        while let bytes = try input.read(upToCount: 1_048_576), !bytes.isEmpty { hash.update(data: bytes) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        let diagnostics = Pipe()
        let command = URL(fileURLWithPath: executable)
        process.executableURL = command
        process.arguments = arguments
        process.standardError = diagnostics
        try process.run()
        let output = diagnostics.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw PatchFailure(message.isEmpty ? "\(command.lastPathComponent) could not complete the operation." : message)
        }
    }
}

@MainActor
private final class PatcherGUI: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        let defaultApp = URL(fileURLWithPath: "/Applications/PhotoCraft.app")
        choose(FileManager.default.fileExists(atPath: defaultApp.path) ? defaultApp : pickApp())
    }

    private func pickApp() -> URL? {
        let picker = NSOpenPanel()
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowedContentTypes = [.applicationBundle]
        picker.prompt = "Choose"
        picker.message = "Choose your installed PhotoCraft.app."
        return picker.runModal() == .OK ? picker.url : nil
    }

    private func choose(_ app: URL?) {
        guard let app, let resources = Bundle.main.resourceURL else { NSApp.terminate(nil); return }
        do {
            let patch = try InPlacePatch(app: app, resources: resources)
            let restoring = try patch.isPatched()
            let confirmation = NSAlert()
            confirmation.messageText = restoring ? "Restore official PhotoCraft?" : "Patch your installed PhotoCraft?"
            confirmation.informativeText = restoring
                ? "\(patch.app.path)\n\nPluginCraft will restore the original signed app from its backup."
                : "\(patch.app.path)\n\nPluginCraft will keep a backup and add the CCX panel host to this copy. The modified app will use a local signature."
            confirmation.addButton(withTitle: restoring ? "Restore" : "Apply Patch")
            confirmation.addButton(withTitle: "Cancel")
            confirmation.addButton(withTitle: "Choose App…")
            let response = confirmation.runModal()
            if response == .alertThirdButtonReturn { choose(pickApp()); return }
            guard response == .alertFirstButtonReturn else { NSApp.terminate(nil); return }
            try patch.checkNotRunning()
            perform(patch, restoring: restoring)
        } catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
        }
    }

    private func perform(_ patch: InPlacePatch, restoring: Bool) {
        let progress = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        progress.title = "PluginCraft"
        let indicator = NSProgressIndicator(frame: NSRect(x: 20, y: 28, width: 24, height: 24))
        indicator.style = .spinning
        indicator.startAnimation(nil)
        let label = NSTextField(labelWithString: restoring ? "Restoring PhotoCraft…" : "Verifying and patching PhotoCraft…")
        label.frame = NSRect(x: 56, y: 28, width: 275, height: 22)
        progress.contentView?.addSubview(indicator)
        progress.contentView?.addSubview(label)
        progress.center()
        progress.makeKeyAndOrderFront(nil)
        Task { @MainActor in
            let result = await Task.detached {
                Result { if restoring { try patch.restore() } else { try patch.apply() } }
            }.value
            progress.orderOut(nil)
            switch result {
            case .failure(let error): NSAlert(error: error).runModal()
            case .success:
                let alert = NSAlert()
                alert.messageText = restoring ? "PhotoCraft restored" : "PhotoCraft patched"
                alert.informativeText = restoring ? "The original signed PhotoCraft app is back in place." :
                    "In PhotoCraft, choose Filter → Plug-ins → Open Photoshop CCX…"
                alert.addButton(withTitle: "Open PhotoCraft")
                alert.addButton(withTitle: "Done")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(patch.app) }
            }
            NSApp.terminate(nil)
        }
    }
}

@main
private enum PatcherMain {
    @MainActor static func main() {
        #if PATCHER_TESTING
        let arguments = CommandLine.arguments
        if arguments.count == 4 {
            do {
                let patch = try InPlacePatch(app: URL(fileURLWithPath: arguments[2]), resources: URL(fileURLWithPath: arguments[3]))
                switch arguments[1] {
                case "apply": try patch.apply()
                case "restore": try patch.restore()
                default: exit(2)
                }
                return
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        #endif
        let app = NSApplication.shared
        let delegate = PatcherGUI()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
