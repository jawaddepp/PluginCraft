import CryptoKit
import Darwin
import Foundation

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

    init(directory: URL) {
        let path = directory.standardizedFileURL
        self.directory = path.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(path.lastPathComponent, isDirectory: true)
    }

    static func current() -> SavedCCXLibrary {
        let environment = ProcessInfo.processInfo.environment
        let base: URL
        if let profile = environment["PHOTOCRAFT_CONFIG_DIR"], !profile.isEmpty {
            base = URL(fileURLWithPath: profile, isDirectory: true).appendingPathComponent("PluginCraft", isDirectory: true)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            base = support.appendingPathComponent("PluginCraft", isDirectory: true)
        }
        return SavedCCXLibrary(directory: base.appendingPathComponent("Saved Plug-ins", isDirectory: true))
    }

    func entries() throws -> [Entry] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        return try withDirectoryLock(LOCK_SH) { try listEntries() }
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
        let target = fileURL(for: panel.id)
        let resolvedSource = source.resolvingSymlinksInPath()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try checkDirectory()
        guard Revision(resolvedSource) != nil else { throw SavedCCXError("Choose a regular CCX file.") }
        let stage = directory.appendingPathComponent(".\(UUID().uuidString).ccx", isDirectory: false)
        defer { try? manager.removeItem(at: stage) }
        try manager.copyItem(at: resolvedSource, to: stage)
        guard Revision(stage) != nil else { throw SavedCCXError("The plug-in is not a regular CCX file.") }
        let copy = try CCXPackage.loadPanel(stage)
        guard copy.id == panel.id, copy.fingerprint == panel.fingerprint else {
            throw SavedCCXError("The plug-in changed while it was being saved. Reopen the CCX and try again.")
        }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stage.path)
        try withDirectoryLock(LOCK_EX) {
            guard Darwin.rename(stage.path, target.path) == 0 else {
                throw SavedCCXError("PluginCraft could not save the CCX in its library.")
            }
        }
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
