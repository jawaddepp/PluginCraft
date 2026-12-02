import CryptoKit
import Darwin
import Foundation

struct PanelFolderGrants {
    struct Grant {
        let id: String
        let root: URL
        let device: UInt64
        let inode: UInt64
    }

    private struct Record: Codable {
        let bookmark: Data
        let volume: String?
        let device: UInt64
        let inode: UInt64
    }

    private enum Failure: LocalizedError {
        case invalidURL, unavailable, hostStorage

        var errorDescription: String? {
            switch self {
            case .invalidURL: "Invalid local file URL."
            case .unavailable: "The folder is no longer available. Select it again to grant access."
            case .hostStorage: "Choose a folder outside PluginCraft’s private storage."
            }
        }
    }

    private let storage: URL
    private let grants: URL

    init(directory: URL, fingerprint: String) {
        storage = directory.standardizedFileURL.resolvingSymlinksInPath()
        let key = SHA256.hash(data: Data(fingerprint.utf8)).map { String(format: "%02x", $0) }.joined()
        grants = storage.appendingPathComponent(key, isDirectory: true)
    }

    func grant(_ folder: URL) throws -> Grant {
        let id = UUID().uuidString
        let selected = try validatedFolder(folder, id: id)
        if let existing = try availableGrants().first(where: { $0.root.path == selected.root.path }) {
            return existing
        }

        let bookmark = try selected.root.bookmarkData(options: [.minimalBookmark])
        try FileManager.default.createDirectory(at: grants, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try checkStorageDirectory()
        let record = Record(bookmark: bookmark, volume: volumeID(selected.root),
                            device: selected.device, inode: selected.inode)
        try JSONEncoder().encode(record)
            .write(to: recordURL(id), options: .atomic)
        return selected
    }

    func resolve(id: String) throws -> Grant {
        guard UUID(uuidString: id)?.uuidString == id else { throw Failure.unavailable }
        try checkStorageDirectory()
        let record = try readRecord(recordURL(id))
        var stale = false
        let folder = try URL(resolvingBookmarkData: record.bookmark, options: [.withoutUI, .withoutMounting],
                             relativeTo: nil, bookmarkDataIsStale: &stale)
        let selected = try validatedFolder(folder, id: id)
        let sameVolume = if let volume = record.volume {
            volumeID(selected.root) == volume
        } else {
            selected.device == record.device
        }
        guard sameVolume, selected.inode == record.inode else { throw Failure.unavailable }
        return selected
    }

    func resolve(fileURL: String) throws -> (Grant, String) {
        let path = try Self.localPath(fileURL)
        let selected = try availableGrants().filter { Self.contains($0.root.path, path) }
            .max { $0.root.path.utf8.count < $1.root.path.utf8.count }
        guard let selected else { throw Failure.unavailable }
        let root = selected.root.path
        let prefix = root == "/" ? "/" : root + "/"
        let relative = root == path ? "" : String(path.dropFirst(prefix.count))
        return (selected, relative)
    }

    private func availableGrants() throws -> [Grant] {
        guard FileManager.default.fileExists(atPath: grants.path) else { return [] }
        try checkStorageDirectory()
        return try FileManager.default.contentsOfDirectory(at: grants, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { try? resolve(id: $0.deletingPathExtension().lastPathComponent) }
    }

    private func recordURL(_ id: String) -> URL {
        grants.appendingPathComponent(id).appendingPathExtension("json")
    }

    private func volumeID(_ url: URL) -> String? {
        try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    private func checkStorageDirectory() throws {
        guard grants.resolvingSymlinksInPath().path == grants.path else { throw Failure.unavailable }
    }

    private func readRecord(_ url: URL) throws -> Record {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        let maxSize = 64 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= maxSize,
              let data = try file.read(upToCount: maxSize + 1), data.count <= maxSize else {
            throw Failure.unavailable
        }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    private func validatedFolder(_ folder: URL, id: String) throws -> Grant {
        guard folder.isFileURL, folder.host == nil || folder.host == "" else { throw Failure.invalidURL }
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        let support = storage.resolvingSymlinksInPath().pathComponents
        let chosen = root.pathComponents
        let sameComponent: (String, String) -> Bool = { $0.caseInsensitiveCompare($1) == .orderedSame }
        guard !support.starts(with: chosen, by: sameComponent), !chosen.starts(with: support, by: sameComponent) else {
            throw Failure.hostStorage
        }
        let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.unavailable }
        return Grant(id: id, root: root, device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino)
    }

    private static func contains(_ root: String, _ path: String) -> Bool {
        root == path || path.hasPrefix(root == "/" ? root : root + "/")
    }

    private static func localPath(_ url: String) throws -> String {
        // Legacy UXP code concatenates "file:" and nativePath verbatim. The single-slash
        // form preserves literal percent signs and hashes. Canonical file:/// URLs use
        // percent encoding, decoded separately per component to keep separators structural.
        guard url.utf8.count <= Int(MAXPATHLEN) * 4 else { throw Failure.invalidURL }
        let encoded = url.hasPrefix("file:///")
        guard encoded || (url.hasPrefix("file:/") && !url.hasPrefix("file://")) else { throw Failure.invalidURL }
        let path = url.dropFirst(encoded ? 8 : 6)
        if path.isEmpty { return "/" }
        guard !path.hasPrefix("/"), !encoded || (!path.contains("?") && !path.contains("#")) else {
            throw Failure.invalidURL
        }
        let withoutTrailingSlash = path.hasSuffix("/") ? path.dropLast() : path
        let segments = try withoutTrailingSlash.split(separator: "/", omittingEmptySubsequences: false).map { segment in
            let raw = String(segment)
            let decoded = encoded ? raw.removingPercentEncoding : raw
            guard let decoded, !decoded.isEmpty, decoded != ".", decoded != "..", !decoded.contains("/"),
                  decoded.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.invalidURL }
            return decoded
        }
        return "/" + segments.joined(separator: "/")
    }
}
