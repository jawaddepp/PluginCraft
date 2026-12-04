import CryptoKit
import Darwin
import Foundation
import ImageIO

// Generate a display-sized preview directly from a file that the panel already
// has permission to read. The caller owns the open, pinned file descriptor.
enum PanelLocalPreview {
    private static let inputLimit = 64 * 1_024 * 1_024
    private static let outputLimit = 1 * 1_024 * 1_024
    private static let maximumEdge = 384
    private static let rasterTypes: Set<String> = [
        "public.png", "public.jpeg", "public.tiff", "org.webmproject.webp",
        "com.compuserve.gif", "com.adobe.photoshop-image"
    ]

    private enum PreviewError: LocalizedError {
        case file, dimensions, rendering

        var errorDescription: String? {
            switch self {
            case .file: "The preview source is not a supported image or could not be read."
            case .dimensions: "The image is too large to preview."
            case .rendering: "The image preview could not be created."
            }
        }
    }

    static func make(file: FileHandle, length: Int) throws -> Data {
        guard (1...inputLimit).contains(length) else { throw PreviewError.dimensions }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let bytes = try file.read(upToCount: length + 1), bytes.count == length,
              let source = CGImageSourceCreateWithData(bytes as CFData, options),
              let type = CGImageSourceGetType(source) as String?, rasterTypes.contains(type),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw PreviewError.file }
        guard (1...32_768).contains(width), (1...32_768).contains(height),
              width <= 67_108_864 / height else { throw PreviewError.dimensions }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumEdge
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              (1...maximumEdge).contains(image.width), (1...maximumEdge).contains(image.height),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw PreviewError.rendering
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let result = NSMutableData()
        guard let thumbnail = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(result, "public.png" as CFString, 1, nil) else {
            throw PreviewError.rendering
        }
        CGImageDestinationAddImage(destination, thumbnail, nil)
        guard CGImageDestinationFinalize(destination),
              (1...outputLimit).contains(result.length) else { throw PreviewError.rendering }
        return result as Data
    }
}

actor PanelPreviewCache {
    static let shared = PanelPreviewCache()

    struct Key: Hashable, Sendable {
        fileprivate let filename: String

        init(panelFingerprint: String, assetURL: String, authorization: String) {
            var hash = SHA256()
            for component in [panelFingerprint, assetURL, authorization] {
                var length = UInt64(component.utf8.count).bigEndian
                withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
                hash.update(data: Data(component.utf8))
            }
            filename = hash.finalize().map { String(format: "%02x", $0) }.joined() + ".preview"
        }
    }

    struct Entry: Sendable {
        let data: Data
        let contentType: String
    }

    private struct Record: Codable {
        let expiresAt: Date
        let contentType: String
        let data: Data
    }

    private static let imageLimit = 6 * 1_024 * 1_024
    private static let recordLimit = imageLimit + 4_096
    private static let maximumAge: TimeInterval = 24 * 60 * 60
    private let directory: URL
    private let maximumBytes: Int
    private let maximumEntries: Int

    init(directory: URL? = nil, maximumBytes: Int = 96 * 1_024 * 1_024, maximumEntries: Int = 768) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        self.directory = directory ?? caches.appendingPathComponent("PluginCraft/Panel Previews", isDirectory: true)
        self.maximumBytes = maximumBytes
        self.maximumEntries = maximumEntries
    }

    func read(_ key: Key, now: Date = .now) -> Entry? {
        withDirectory(create: false) { directoryFD -> Entry? in
            let fd = openat(directoryFD, key.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var stat = Darwin.stat()
            guard fstat(fd, &stat) == 0, stat.st_mode & S_IFMT == S_IFREG, stat.st_uid == geteuid(),
                  (1...Self.recordLimit).contains(Int(stat.st_size)),
                  let data = try? file.read(upToCount: Self.recordLimit + 1), data.count == stat.st_size,
                  let record = try? PropertyListDecoder().decode(Record.self, from: data),
                  record.expiresAt > now, record.expiresAt <= now.addingTimeInterval(Self.maximumAge),
                  Self.validImage(record.data, contentType: record.contentType) else {
                _ = unlinkat(directoryFD, key.filename, 0)
                return nil
            }
            Self.touch(fd, now)
            return Entry(data: record.data, contentType: record.contentType)
        } ?? nil
    }

    func store(_ entry: Entry, for key: Key, expiresAt: Date, now: Date = .now) {
        guard expiresAt > now, maximumEntries > 0,
              let contentType = entry.contentType.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased(),
              Self.validImage(entry.data, contentType: contentType) else { return }
        let record = Record(expiresAt: min(expiresAt, now.addingTimeInterval(Self.maximumAge)),
                            contentType: contentType, data: entry.data)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let encoded = try? encoder.encode(record),
              encoded.count <= min(Self.recordLimit, maximumBytes) else { return }
        _ = withDirectory(create: true) { directoryFD in
            let temporary = ".\(UUID().uuidString).preview"
            let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer {
                try? file.close()
                _ = unlinkat(directoryFD, temporary, 0)
            }
            try file.write(contentsOf: encoded)
            Self.touch(fd, now)
            guard renameat(directoryFD, temporary, directoryFD, key.filename) == 0 else { return }
            trim(directoryFD: directoryFD, keeping: key.filename)
        }
    }

    private func withDirectory<Result>(create: Bool, _ body: (Int32) throws -> Result) -> Result? {
        do {
            if create {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var stat = Darwin.stat()
            guard fstat(fd, &stat) == 0, stat.st_uid == geteuid(), stat.st_mode & 0o777 == 0o700,
                  flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
            return try body(fd)
        } catch {
            return nil
        }
    }

    private func trim(directoryFD: Int32, keeping current: String) {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in files where name.hasPrefix(".") && name.hasSuffix(".preview") {
            if UUID(uuidString: String(name.dropFirst().dropLast(".preview".count))) != nil {
                _ = unlinkat(directoryFD, name, 0)
            }
        }
        let entries = files.compactMap { name -> (name: String, size: Int, touched: timespec)? in
            guard name.utf8.count == 72, name.hasSuffix(".preview"),
                  name.utf8.prefix(64).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            var stat = Darwin.stat()
            guard fstatat(directoryFD, name, &stat, AT_SYMLINK_NOFOLLOW) == 0, stat.st_uid == geteuid(),
                  stat.st_mode & S_IFMT == S_IFREG else { return nil }
            guard (1...Self.recordLimit).contains(Int(stat.st_size)) else {
                _ = unlinkat(directoryFD, name, 0)
                return nil
            }
            return (name, Int(stat.st_size), stat.st_mtimespec)
        }.sorted { lhs, rhs in
            if (lhs.name == current) != (rhs.name == current) { return lhs.name == current }
            if lhs.touched.tv_sec != rhs.touched.tv_sec { return lhs.touched.tv_sec > rhs.touched.tv_sec }
            return lhs.touched.tv_nsec > rhs.touched.tv_nsec
        }
        var bytes = 0
        var overBudget = false
        for (index, entry) in entries.enumerated() {
            guard !overBudget, index < maximumEntries, entry.size <= maximumBytes - bytes else {
                overBudget = true
                _ = unlinkat(directoryFD, entry.name, 0)
                continue
            }
            bytes += entry.size
        }
    }

    private static func touch(_ fd: Int32, _ now: Date) {
        let seconds = now.timeIntervalSince1970
        guard seconds.isFinite, (0...32_503_680_000).contains(seconds) else { return }
        let time = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - seconds.rounded(.down)) * 1_000_000_000))
        var times = [time, time]
        _ = futimens(fd, &times)
    }

    private static func validImage(_ data: Data, contentType: String) -> Bool {
        guard !data.isEmpty, data.count <= imageLimit else { return false }
        let type: String
        switch contentType {
        case "image/png": type = "public.png"
        case "image/jpeg": type = "public.jpeg"
        case "image/webp": type = "org.webmproject.webp"
        case "image/gif": type = "com.compuserve.gif"
        default: return false
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == type,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8_192).contains(width), (1...8_192).contains(height) else { return false }
        return width * height <= 25_000_000
    }
}
