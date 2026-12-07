import AppKit
import CryptoKit
import Darwin
import UniformTypeIdentifiers

private struct PatchFailure: LocalizedError {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

private struct InPlacePatch: Sendable {
    private static let bundleID = "ai.storyteller.photocraft"
    private static let marker = "PluginCraftInPlacePatch"
    private static let originalHashMarker = "PluginCraftOriginalExecutableSHA256"
    private static let transactionMarker = ".plugincraft-transaction"
    private static let originalRequirement =
        #"=anchor apple generic and identifier "ai.storyteller.photocraft" and certificate leaf[subject.OU] = "DJ6XS33FX8""#
    private let resources: URL?
    private let manifest: PatchResolver.Manifest?
    private let stockVersion: String
    private let originalExecutableSHA256: String?
    let app: URL

    init(app: URL, resources: URL) throws {
        self.app = app.resolvingSymlinksInPath().standardizedFileURL
        self.resources = resources
        // The resolver's bounded parser: formats 1 and 2, arm64, exact digests, and a declared
        // format 2 size of at most 1 GiB. Anything else fails before the app is touched.
        let manifest = try PatchResolver.readManifest(resources)
        self.manifest = manifest
        stockVersion = manifest.stockVersion
        originalExecutableSHA256 = manifest.stockExecutableSHA256
    }

    /// Restoring uses the signed backup beside the selected app, including backups made by
    /// older patchers. It must work offline without finding or downloading another payload.
    init(restoring app: URL) throws {
        self.app = app.resolvingSymlinksInPath().standardizedFileURL
        resources = nil
        manifest = nil
        let selected = try Self.selection(self.app)
        stockVersion = selected.version
        let bytes = try Data(contentsOf: self.app.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        let originalHash: String?
        if let marker = info?[Self.originalHashMarker] {
            guard let hash = marker as? String, hash.count == 64,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw PatchFailure("The original PhotoCraft fingerprint in this patched app is invalid.")
            }
            originalHash = hash
        } else {
            originalHash = nil
        }
        originalExecutableSHA256 = originalHash
    }

    static func selection(_ app: URL) throws -> (version: String, patched: Bool) {
        let bytes = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID,
              let version = info["CFBundleShortVersionString"] as? String else {
            throw PatchFailure("Choose the official PhotoCraft.app.")
        }
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            throw PatchFailure("PhotoCraft has an unreadable version number.")
        }
        return (version, info[marker] as? Int == 1)
    }

    var backupFolder: URL {
        // Preserve the original location for older patchers. A newer official app can
        // replace a patched bundle, leaving its previous signed backup beside it.
        let versionSuffix = stockVersion == "0.23.1" ? "" : "-v\(stockVersion)"
        return parent.appendingPathComponent(".\(app.lastPathComponent).plugincraft-backup\(versionSuffix)")
    }

    private var backupApp: URL { backupFolder.appendingPathComponent(app.lastPathComponent) }
    private var parent: URL { app.deletingLastPathComponent() }
    private var stagePrefix: String { ".\(app.lastPathComponent).plugincraft-stage-" }

    func isPatched() throws -> Bool {
        let activeInfo = try info(at: app)
        guard activeInfo["CFBundleIdentifier"] as? String == Self.bundleID else {
            throw PatchFailure("Choose the official PhotoCraft.app.")
        }
        return activeInfo[Self.marker] as? Int == 1
    }

    func apply() throws {
        try withDestinationLock {
            try applyLocked()
        }
    }

    private func applyLocked() throws {
        guard let manifest, let resources else { throw PatchFailure("Select a matching patch before applying it.") }
        try validateOriginal(app)
        let payload = try preflightPayload(manifest, resources: resources)
        try recoverInterruptedBackup()
        cleanAbandonedStages()

        let fileManager = FileManager.default
        // A tool may still be running when the patcher is killed. Each attempt writes to its
        // own directory so an orphaned tool cannot write into the next attempt or the backup.
        let stage = parent.appendingPathComponent(stagePrefix + UUID().uuidString)
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: stage) }
        try markTransaction(stage)
        let stagedApp = stage.appendingPathComponent(app.lastPathComponent)
        try run("/usr/bin/ditto", [app.path, stagedApp.path])
        try validateOriginal(stagedApp)

        let executable = executable(at: stagedApp)
        let newExecutable = executable.deletingLastPathComponent().appendingPathComponent("PhotoCraft-patched")
        if manifest.formatVersion == 1 {
            try run("/usr/bin/bspatch", [executable.path, newExecutable.path, payload.path])
        } else {
            // Format 2 replaces the verified official executable with the complete patched one.
            guard let size = manifest.patchedExecutableSize else { throw PatchFailure("This PluginCraft patch package is unsupported.") }
            try PatchPayload.inflateGzip(payload, to: newExecutable, expectedSize: size, expectedSHA256: manifest.patchedExecutableSHA256)
            guard try FileManager.default.attributesOfItem(atPath: newExecutable.path)[.size] as? Int64 == size else {
                throw PatchFailure("The patched executable failed verification.")
            }
        }
        guard try sha256(newExecutable) == manifest.patchedExecutableSHA256 else {
            throw PatchFailure("The patched executable failed verification.")
        }
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: newExecutable.path)
        try fileManager.removeItem(at: executable)
        try fileManager.moveItem(at: newExecutable, to: executable)

        let frameworks = stagedApp.appendingPathComponent("Contents/Frameworks")
        try fileManager.createDirectory(at: frameworks, withIntermediateDirectories: true)
        try normalizeResourceDirectory(frameworks)
        let library = frameworks.appendingPathComponent("libPluginCraftHost.dylib")
        let bundleResources = stagedApp.appendingPathComponent("Contents/Resources")
        try copyResource("libPluginCraftHost.dylib", to: library)
        try copyResource("PanelRuntime", to: bundleResources.appendingPathComponent("PanelRuntime"))
        try copyResource("LICENSE-PluginCraft", to: bundleResources.appendingPathComponent("LICENSE-PluginCraft"))
        let launcher = executable.deletingLastPathComponent().appendingPathComponent("PluginCraftLaunch")
        try copyResource("PluginCraftLaunch", to: launcher)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
        var editedInfo = try info(at: stagedApp)
        editedInfo["CFBundleExecutable"] = "PluginCraftLaunch"
        editedInfo["LSMinimumSystemVersion"] = "13.0"
        editedInfo[Self.marker] = 1
        editedInfo[Self.originalHashMarker] = manifest.stockExecutableSHA256
        let serialized = try PropertyListSerialization.data(fromPropertyList: editedInfo, format: .xml, options: 0)
        try serialized.write(to: stagedApp.appendingPathComponent("Contents/Info.plist"), options: .atomic)

        for component in [library, executable, stagedApp] {
            try run("/usr/bin/codesign", ["--force", "--sign", "-", component.path])
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path])
        try validateOriginal(app)
        try rename(stage, to: backupFolder, flags: UInt32(RENAME_EXCL))
        #if PATCHER_TESTING
        pauseForTest("before-apply-swap")
        #endif
        try exchange()
    }

    func restore() throws {
        try withDestinationLock {
            try restoreLocked()
        }
    }

    private func restoreLocked() throws {
        if try !isPatched() {
            try validateOriginal(app)
            try recoverInterruptedBackup()
            return
        }
        guard try info(at: app)["CFBundleShortVersionString"] as? String == stockVersion else {
            throw PatchFailure("Use the PluginCraft patcher for this installed PhotoCraft version to restore it.")
        }
        guard let entries = try transactionEntries(backupFolder),
              entries.contains(app.lastPathComponent),
              entries.isSubset(of: [app.lastPathComponent, Self.transactionMarker]),
              try isDirectoryWithoutFollowingLinks(backupApp) else {
            throw PatchFailure("The original PhotoCraft backup for this copy is unavailable.")
        }
        try validateOriginal(backupApp)
        // Mark older backups before swapping so a retry can clean up if Restore is interrupted.
        try markTransaction(backupFolder)
        try exchange()
        #if PATCHER_TESTING
        pauseForTest("after-restore-swap")
        #endif
        // The original bundle is active after the exchange. The remaining copy is the patch.
        try? FileManager.default.removeItem(at: backupFolder)
    }

    /// The payload the manifest's format names must be the only payload present and must
    /// carry that format's header. Checked before any copy, backup or swap is attempted.
    private func preflightPayload(_ manifest: PatchResolver.Manifest, resources: URL) throws -> URL {
        let other = manifest.formatVersion == 2 ? PatchPayload.bsdiffName : PatchPayload.gzipName
        guard try fileStatus(resources.appendingPathComponent(other)) == nil else {
            throw PatchFailure("This PluginCraft patch package contains a payload for a different format.")
        }
        let payload = resources.appendingPathComponent(manifest.payloadName)
        try PatchPayload.checkHeader(payload, manifest: manifest)
        return payload
    }

    private func withDestinationLock(_ operation: () throws -> Void) throws {
        try requireWritableDestination()
        let lockPath = parent.appendingPathComponent(".\(app.lastPathComponent).plugincraft-lock").path
        let fd = Darwin.open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else {
            if errno == EWOULDBLOCK {
                throw PatchFailure("PluginCraft is already patching or restoring this copy of PhotoCraft.")
            }
            throw currentPOSIXError()
        }
        defer { Darwin.close(fd) }
        var details = stat()
        guard fstat(fd, &details) == 0,
              details.st_mode & S_IFMT == S_IFREG, details.st_uid == geteuid(), details.st_nlink == 1 else {
            throw PatchFailure("PluginCraft could not verify the transaction lock beside this app.")
        }
        // Leave the lock file in place. Unlinking it would allow another process to lock a
        // different inode even while a process still holds the original lock.
        try operation()
    }

    private func transactionEntries(_ directory: URL) throws -> Set<String>? {
        guard let details = try fileStatus(directory) else { return nil }
        guard details.st_mode & S_IFMT == S_IFDIR, details.st_uid == geteuid(), details.st_mode & 0o077 == 0 else {
            throw PatchFailure("PluginCraft could not verify the backup or staging directory beside this app.")
        }
        return Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    private func markTransaction(_ directory: URL) throws {
        let marker = directory.appendingPathComponent(Self.transactionMarker)
        if try isMarkedTransaction(directory) { return }
        let fd = Darwin.open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw currentPOSIXError() }
        Darwin.close(fd)
    }

    private func isMarkedTransaction(_ directory: URL) throws -> Bool {
        let marker = directory.appendingPathComponent(Self.transactionMarker)
        guard let details = try fileStatus(marker) else { return false }
        return details.st_mode & S_IFMT == S_IFREG && details.st_uid == geteuid()
            && details.st_nlink == 1 && details.st_size == 0 && details.st_mode & 0o077 == 0
    }

    private func recoverInterruptedBackup() throws {
        // Call only after the live app has passed exact stock verification. A marked folder
        // here contains a patch that never swapped in, or one left after a successful Restore.
        guard let entries = try transactionEntries(backupFolder) else { return }
        guard entries.isSubset(of: [app.lastPathComponent, Self.transactionMarker]),
              try entries.isEmpty || isMarkedTransaction(backupFolder) else {
            throw PatchFailure("An unrecognized PluginCraft backup already exists beside this app. Keep it and move it to a safe location before continuing.")
        }
        try FileManager.default.removeItem(at: backupFolder)
    }

    private func cleanAbandonedStages() {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: parent.path) else { return }
        for name in names where name.hasPrefix(stagePrefix) && UUID(uuidString: String(name.dropFirst(stagePrefix.count))) != nil {
            let stage = parent.appendingPathComponent(name)
            guard let entries = try? transactionEntries(stage),
                  entries.isSubset(of: [app.lastPathComponent, Self.transactionMarker]),
                  (entries.isEmpty || (try? isMarkedTransaction(stage)) == true) else { continue }
            try? fileManager.removeItem(at: stage)
        }
    }

    private func fileStatus(_ file: URL) throws -> stat? {
        var details = stat()
        if Darwin.lstat(file.path, &details) == 0 { return details }
        if errno == ENOENT { return nil }
        throw currentPOSIXError()
    }

    private func isDirectoryWithoutFollowingLinks(_ file: URL) throws -> Bool {
        guard let details = try fileStatus(file) else { return false }
        return details.st_mode & S_IFMT == S_IFDIR
    }

    private func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    #if PATCHER_TESTING
    private func pauseForTest(_ point: String) {
        if ProcessInfo.processInfo.environment["PLUGINCRAFT_TEST_PAUSE"] == point {
            Darwin.raise(SIGSTOP)
        }
    }
    #endif

    func checkNotRunning() throws {
        try Self.checkNotRunning(app)
    }

    static func checkNotRunning(_ app: URL) throws {
        let path = app.resolvingSymlinksInPath().standardizedFileURL.path
        let running = NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == path && !$0.isTerminated
        }
        guard !running else { throw PatchFailure("Save your work and quit PhotoCraft before continuing.") }
    }

    private func exchange() throws {
        try checkNotRunning()
        try rename(app, to: backupApp, flags: UInt32(RENAME_SWAP))
    }

    private func rename(_ from: URL, to: URL, flags: UInt32) throws {
        let result = from.withUnsafeFileSystemRepresentation { source in
            to.withUnsafeFileSystemRepresentation { target in
                renameatx_np(AT_FDCWD, source, AT_FDCWD, target, flags)
            }
        }
        guard result == 0 else { throw currentPOSIXError() }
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
              originalInfo["CFBundleShortVersionString"] as? String == stockVersion,
              originalInfo["CFBundleExecutable"] as? String == "PhotoCraft",
              originalInfo[Self.marker] == nil else {
            throw PatchFailure("This patch supports the exact official PhotoCraft \(stockVersion) macOS build.")
        }
        if let originalExecutableSHA256, try sha256(executable(at: bundle)) != originalExecutableSHA256 {
            throw PatchFailure("The official PhotoCraft \(stockVersion) executable does not match the verified patch fingerprint.")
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
        guard let resources else { throw PatchFailure("The matching PluginCraft resources are unavailable.") }
        try FileManager.default.copyItem(at: resources.appendingPathComponent(name), to: destination)
        // Download staging stays private. Installed app resources must also be readable
        // by another account using a shared /Applications copy, as bundled payloads are.
        if name == "PanelRuntime" {
            try normalizeResourceDirectory(destination)
            for script in try FileManager.default.contentsOfDirectory(atPath: destination.path) {
                try normalizeResource(destination.appendingPathComponent(script))
            }
        } else {
            try normalizeResource(destination)
        }
    }

    private func normalizeResourceDirectory(_ directory: URL) throws {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PatchFailure("A PluginCraft resource directory is invalid.") }
        defer { Darwin.close(fd) }
        guard fchmod(fd, mode_t(0o755)) == 0 else { throw currentPOSIXError() }
    }

    private func normalizeResource(_ file: URL) throws {
        let fd = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PatchFailure("A PluginCraft resource is not a regular file.") }
        defer { Darwin.close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw PatchFailure("A PluginCraft resource is not a regular file.")
        }
        guard fchmod(fd, mode_t(0o644)) == 0 else { throw currentPOSIXError() }
    }

    private func sha256(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256()
        // Each chunk is an autoreleased NSData. Drain it per chunk, or hashing the official
        // executable keeps its full size resident until the operation ends.
        while try autoreleasepool(invoking: {
            guard let bytes = try input.read(upToCount: 1_048_576), !bytes.isEmpty else { return false }
            hash.update(data: bytes)
            return true
        }) {}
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
    private var operation: Task<Void, Never>?
    private var progressWindow: NSWindow?
    private var progressLabel: NSTextField?
    private var byteLabel: NSTextField?
    private var progressBar: NSProgressIndicator?
    private var cancelButton: NSButton?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        let defaultApp = URL(fileURLWithPath: "/Applications/PhotoCraft.app")
        choose(FileManager.default.fileExists(atPath: defaultApp.path) ? defaultApp : pickApp())
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard operation != nil else { return .terminateNow }
        if cancelButton?.isEnabled == true { cancelLookup() }
        return .terminateCancel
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
            let selected = try InPlacePatch.selection(app)
            let confirmation = NSAlert()
            confirmation.messageText = selected.patched ? "Restore official PhotoCraft?" : "Add PluginCraft to PhotoCraft \(selected.version)?"
            confirmation.informativeText = selected.patched
                ? "\(app.path)\n\nRestore the original signed app from its backup. An internet connection is unnecessary."
                : "\(app.path)\n\nPluginCraft selects the verified patch for this exact build automatically. If needed, it downloads compatible support from GitHub. The original app is kept as a backup."
            confirmation.addButton(withTitle: selected.patched ? "Restore" : "Apply Patch")
            confirmation.addButton(withTitle: "Cancel")
            confirmation.addButton(withTitle: "Choose App…")
            let response = confirmation.runModal()
            if response == .alertThirdButtonReturn { choose(pickApp()); return }
            guard response == .alertFirstButtonReturn else { NSApp.terminate(nil); return }
            perform(app, resources: resources, restoring: selected.patched)
        } catch {
            showFailure(error, app: app, resources: resources, restoring: false)
        }
    }

    @objc private func cancelLookup() {
        operation?.cancel()
        cancelButton?.isEnabled = false
        progressLabel?.stringValue = "Cancelling download…"
    }

    private func showProgress(restoring: Bool) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 470, height: 154), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "PluginCraft"
        let label = NSTextField(wrappingLabelWithString: restoring ? "Restoring the original PhotoCraft…" : "Checking PhotoCraft compatibility…")
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        let details = NSTextField(labelWithString: restoring ? "Your signed backup stays on this Mac." : "Selecting support for your installed version.")
        details.textColor = .secondaryLabelColor
        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelLookup))
        cancel.keyEquivalent = "\u{1b}"
        cancel.isEnabled = !restoring
        for view in [label, details, bar, cancel] { view.translatesAutoresizingMaskIntoConstraints = false; window.contentView?.addSubview(view) }
        guard let content = window.contentView else { return }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            label.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            details.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            details.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            bar.topAnchor.constraint(equalTo: details.bottomAnchor, constant: 12),
            cancel.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            cancel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16)
        ])
        progressWindow = window; progressLabel = label; byteLabel = details; progressBar = bar; cancelButton = cancel
        window.center(); window.makeKeyAndOrderFront(nil)
    }

    private func updateProgress(_ progress: PatchResolutionProgress) {
        guard cancelButton?.isEnabled == true else { return }
        progressLabel?.stringValue = progress.stage
        if let completed = progress.completedBytes, let total = progress.totalBytes, total > 0 {
            progressBar?.isIndeterminate = false
            progressBar?.maxValue = Double(total)
            progressBar?.doubleValue = Double(completed)
            byteLabel?.stringValue = "\(ByteCountFormatter.string(fromByteCount: completed, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
        } else {
            progressBar?.isIndeterminate = true
            progressBar?.startAnimation(nil)
            byteLabel?.stringValue = "PhotoCraft remains unchanged while support is prepared."
        }
    }

    private func perform(_ app: URL, resources: URL, restoring: Bool) {
        showProgress(restoring: restoring)
        operation = Task { @MainActor [self] in
            var downloaded: URL?
            let result: Result<Void, Error>
            do {
                try InPlacePatch.checkNotRunning(app)
                if restoring {
                    let patch = try InPlacePatch(restoring: app)
                    try await Task.detached { try patch.restore() }.value
                } else {
                    let resolved = try await PatchResolver.resolve(app: app, bundledResources: resources) { [weak self] progress in
                        await self?.updateProgress(progress)
                    }
                    downloaded = resolved.temporaryDirectory
                    try Task.checkCancellation()
                    let patch = try InPlacePatch(app: app, resources: resolved.resources)
                    try patch.checkNotRunning()
                    cancelButton?.isEnabled = false
                    progressLabel?.stringValue = "Verifying and applying PluginCraft…"
                    byteLabel?.stringValue = "Keeping the original app as a recoverable backup."
                    progressBar?.isIndeterminate = true; progressBar?.startAnimation(nil)
                    try await Task.detached { try patch.apply() }.value
                }
                result = .success(())
            } catch { result = .failure(error) }
            if let downloaded { try? FileManager.default.removeItem(at: downloaded) }
            progressWindow?.orderOut(nil)
            progressWindow = nil; progressLabel = nil; byteLabel = nil; progressBar = nil; cancelButton = nil; operation = nil
            switch result {
            case .failure(let error) where error is CancellationError:
                choose(app)
            case .failure(let error):
                showFailure(error, app: app, resources: resources, restoring: restoring)
            case .success:
                let alert = NSAlert()
                alert.messageText = restoring ? "PhotoCraft restored" : "PhotoCraft patched"
                alert.informativeText = restoring ? "The original signed PhotoCraft app is back in place." :
                    "In PhotoCraft, choose Filter → Plug-ins → Open Photoshop CCX…\n\nKeep this patcher: it checks compatible support when PhotoCraft changes."
                alert.addButton(withTitle: "Open PhotoCraft")
                alert.addButton(withTitle: "Done")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(app) }
                NSApp.terminate(nil)
            }
        }
    }

    private func showFailure(_ error: Error, app: URL, resources: URL, restoring: Bool) {
        let alert = NSAlert()
        alert.messageText = restoring ? "Could not restore PhotoCraft" : "Could not complete the patch"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Choose App…")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: choose(app)
        case .alertSecondButtonReturn: choose(pickApp())
        default: NSApp.terminate(nil)
        }
    }
}

@main
private enum PatcherMain {
    @MainActor static func main() {
        #if PATCHER_TESTING
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "restore-any" {
            do {
                try InPlacePatch(restoring: URL(fileURLWithPath: arguments[2])).restore()
                return
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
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
