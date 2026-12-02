import CryptoKit
import Darwin
import Foundation

/// PluginCraft's private support folder. Both launchers set `PLUGINCRAFT_SUPPORT_DIR` to the same
/// Application Support folder, so the in-place and separate apps share activations and saved CCX.
enum PluginCraftSupport {
    static func directory(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["PLUGINCRAFT_SUPPORT_DIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("PluginCraft", isDirectory: true)
    }
}

struct SavedCCXLibrary: Sendable {
    struct Entry: Sendable {
        let name: String
        let version: String
        let url: URL
        fileprivate let revision: Revision
        fileprivate let packageID: String
    }

    fileprivate struct Revision: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    private let directory: URL
    /// An earlier library whose plug-ins are copied here once, without changing the original.
    private let legacy: URL?

    init(directory: URL, importingFrom legacy: URL? = nil) {
        func canonical(_ url: URL) -> URL {
            let path = url.standardizedFileURL
            return path.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(path.lastPathComponent, isDirectory: true)
        }
        let resolved = canonical(directory)
        self.directory = resolved
        self.legacy = legacy.map(canonical).flatMap { $0.path == resolved.path ? nil : $0 }
    }

    static func current(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> SavedCCXLibrary {
        let profile = environment["PHOTOCRAFT_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        // Earlier separate-app builds kept the library in the app's PhotoCraft settings folder.
        let profileLibrary = profile.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("PluginCraft/Saved Plug-ins", isDirectory: true)
        }
        if environment["PLUGINCRAFT_SUPPORT_DIR"] == nil, let profileLibrary {
            // A host started without a PluginCraft launcher, such as an isolated test profile.
            return SavedCCXLibrary(directory: profileLibrary)
        }
        let shared = PluginCraftSupport.directory(environment).appendingPathComponent("Saved Plug-ins", isDirectory: true)
        return SavedCCXLibrary(directory: shared, importingFrom: profileLibrary)
    }

    func entries() throws -> [Entry] {
        let manager = FileManager.default
        try importLegacyEntries()
        guard manager.fileExists(atPath: directory.path) else { return [] }
        return try withDirectoryLock(LOCK_SH) { try listEntries() }
    }

    /// Copies each valid plug-in from the earlier library that this library lacks. A marker records
    /// the import, so a plug-in removed here later is not restored. Existing entries are kept.
    private func importLegacyEntries() throws {
        guard let legacy else { return }
        let manager = FileManager.default
        let key = SHA256.hash(data: Data(legacy.path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let marker = directory.appendingPathComponent(".imported-\(key)", isDirectory: false)
        if manager.fileExists(atPath: marker.path) { return }
        let source = SavedCCXLibrary(directory: legacy)
        let candidates = manager.fileExists(atPath: legacy.path) ? try source.entries() : []
        guard !candidates.isEmpty else { return }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        try withDirectoryLock(LOCK_EX) {
            if manager.fileExists(atPath: marker.path) { return }
            for entry in candidates where !manager.fileExists(atPath: fileURL(for: entry.packageID).path) {
                // A plug-in that changed or can't be read stays in the earlier library only.
                guard let panel = try? source.load(entry) else { continue }
                try? store(entry.url, panel: panel)
            }
            let fd = Darwin.open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 || errno == EEXIST else { throw SavedCCXError("PluginCraft could not record its library import.") }
            if fd >= 0 { Darwin.close(fd) }
        }
    }

    private func listEntries() throws -> [Entry] {
        let manager = FileManager.default
        let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                    options: .skipsHiddenFiles)
        return files.compactMap { url in
            guard url.pathExtension == "ccx", let revision = Revision(url),
                  let info = try? CCXPackage.inspect(url) else { return nil }
            let target = fileURL(for: info.id)
            guard url.lastPathComponent == target.lastPathComponent else { return nil }
            return Entry(name: info.name, version: info.version, url: target, revision: revision, packageID: info.id)
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.packageID < rhs.packageID : order == .orderedAscending
        }
    }

    func load(_ entry: Entry) throws -> CCXPackage.Panel {
        try withDirectoryLock(LOCK_SH) {
            try verify(entry)
            return try CCXPackage.loadPanel(entry.url)
        }
    }

    func save(_ source: URL, panel: CCXPackage.Panel) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        let (stage, target) = try stage(source, panel: panel)
        defer { try? manager.removeItem(at: stage) }
        try withDirectoryLock(LOCK_EX) {
            guard Darwin.rename(stage.path, target.path) == 0 else {
                throw SavedCCXError("PluginCraft could not save the CCX in its library.")
            }
        }
    }

    /// `save` for a caller that already holds the exclusive directory lock.
    private func store(_ source: URL, panel: CCXPackage.Panel) throws {
        let (stage, target) = try stage(source, panel: panel)
        defer { try? FileManager.default.removeItem(at: stage) }
        guard Darwin.rename(stage.path, target.path) == 0 else {
            throw SavedCCXError("PluginCraft could not save the CCX in its library.")
        }
    }

    private func stage(_ source: URL, panel: CCXPackage.Panel) throws -> (stage: URL, target: URL) {
        let manager = FileManager.default
        let target = fileURL(for: panel.id)
        let resolvedSource = source.resolvingSymlinksInPath()
        guard Revision(resolvedSource) != nil else { throw SavedCCXError("Choose a regular CCX file.") }
        let stage = directory.appendingPathComponent(".\(UUID().uuidString).ccx", isDirectory: false)
        do {
            try manager.copyItem(at: resolvedSource, to: stage)
            guard Revision(stage) != nil else { throw SavedCCXError("The plug-in is not a regular CCX file.") }
            let copy = try CCXPackage.loadPanel(stage)
            guard copy.id == panel.id, copy.fingerprint == panel.fingerprint else {
                throw SavedCCXError("The plug-in changed while it was being saved. Reopen the CCX and try again.")
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.path)
        } catch {
            try? manager.removeItem(at: stage)
            throw error
        }
        return (stage, target)
    }

    func remove(_ entry: Entry) throws {
        try withDirectoryLock(LOCK_EX) {
            try verify(entry)
            guard Darwin.unlink(entry.url.path) == 0 else {
                throw SavedCCXError("PluginCraft could not remove the saved CCX.")
            }
        }
    }

    private func verify(_ entry: Entry) throws {
        guard entry.url.path == fileURL(for: entry.packageID).path, Revision(entry.url) == entry.revision else {
            throw SavedCCXError("The saved plug-in changed. Reopen the library and select it again.")
        }
    }

    private func withDirectoryLock<T>(_ mode: Int32, _ body: () throws -> T) throws -> T {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SavedCCXError("PluginCraft could not open its saved plug-in library.") }
        defer { Darwin.close(fd) }
        while flock(fd, mode) != 0 {
            if errno != EINTR { throw SavedCCXError("PluginCraft could not lock its saved plug-in library.") }
        }
        return try body()
    }

    private func fileURL(for packageID: String) -> URL {
        let key = SHA256.hash(data: Data(packageID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(key).ccx", isDirectory: false)
    }

    private func checkDirectory() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw SavedCCXError("PluginCraft could not open its saved plug-in library.")
        }
    }
}

private struct SavedCCXError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
