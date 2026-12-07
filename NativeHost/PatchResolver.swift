import CryptoKit
import Darwin
import Foundation
import zlib

struct PatchResolutionProgress: Sendable {
    let stage: String
    let completedBytes: Int64?
    let totalBytes: Int64?

    init(stage: String, completedBytes: Int64? = nil, totalBytes: Int64? = nil) {
        self.stage = stage
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }
}

struct ResolvedPatchResources: Sendable {
    let resources: URL
    let releaseTag: String?
    /// The caller removes this private directory after applying, cancelling, or showing an error.
    let temporaryDirectory: URL?
}

struct PatchResolutionFailure: LocalizedError, Sendable {
    let errorDescription: String?

    init(_ message: String) { errorDescription = message }
}

/// Downloads data resources only; a downloaded patcher's executable is never extracted or run.
/// GitHub's public releases/asset contract: https://docs.github.com/en/rest/releases/assets
/// ZIP records follow PKWARE APPNOTE 6.3.10, sections 4.3.7, 4.3.12 and 4.3.16.
/// https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT
/// The bounded record reader follows this project's existing CCXFile inspection policy.
enum PatchResolver {
    typealias Progress = @Sendable (PatchResolutionProgress) async -> Void

    struct Transport: Sendable {
        let metadata: @Sendable (URL) async throws -> Data
        let download: @Sendable (URL, URL, Int64, @escaping @Sendable (Int64) -> Void) async throws -> Void
        let verifyOfficial: @Sendable (URL) throws -> Void
        let verifyLibrary: @Sendable (URL) throws -> Void
        var temporaryDirectory: @Sendable () throws -> URL = { try makeTemporaryDirectory() }

        static let live = Transport(
            metadata: { url in
                let folder = try makeTemporaryDirectory()
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = folder.appendingPathComponent("releases.json")
                try await PatchHTTP.load(url, destination: file, maximum: 8 << 20, expected: nil, metadata: true)
                return try Data(contentsOf: file)
            },
            download: { url, file, size, progress in
                try await PatchHTTP.load(url, destination: file, maximum: size, expected: size, metadata: false, progress: progress)
            },
            verifyOfficial: { app in
                try verifySignature(app, requirement: #"=anchor apple generic and identifier "ai.storyteller.photocraft" and certificate leaf[subject.OU] = "DJ6XS33FX8""#)
            },
            verifyLibrary: { library in
                try verifySignature(library, requirement: nil)
                try runTool("/usr/bin/lipo", [library.path, "-verify_arch", "arm64"])
            }
        )
    }

    /// Format 1 carries a bsdiff delta (`PhotoCraft.bsdiff`). Format 2 carries the complete
    /// patched executable as one gzip member (`PhotoCraft.gz`) and must declare its exact size.
    struct Manifest: Decodable, Sendable {
        let formatVersion: Int
        let stockVersion: String
        let stockExecutableSHA256: String
        let patchedExecutableSHA256: String
        let architecture: String
        /// Present only in format 2. A present `null`, Bool, string, fraction or overflow is rejected.
        let patchedExecutableSize: Int64?

        private enum CodingKeys: String, CodingKey {
            case formatVersion, stockVersion, stockExecutableSHA256, patchedExecutableSHA256, architecture, patchedExecutableSize
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            formatVersion = try values.decode(Int.self, forKey: .formatVersion)
            stockVersion = try values.decode(String.self, forKey: .stockVersion)
            stockExecutableSHA256 = try values.decode(String.self, forKey: .stockExecutableSHA256)
            patchedExecutableSHA256 = try values.decode(String.self, forKey: .patchedExecutableSHA256)
            architecture = try values.decode(String.self, forKey: .architecture)
            patchedExecutableSize = values.contains(.patchedExecutableSize) ? try values.decode(Int64.self, forKey: .patchedExecutableSize) : nil
        }

        /// The only payload resource this manifest's format may use.
        var payloadName: String { formatVersion == 2 ? PatchPayload.gzipName : PatchPayload.bsdiffName }
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let published_at: String?
        let assets: [Asset]
    }

    private struct Asset: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int64
        let digest: String?
        let state: String
    }

    private struct Candidate {
        let tag: String
        let version: [Int]
        let order: Int
        let url: URL
        let size: Int64
        let digest: String
    }

    static func resolve(app: URL, bundledResources: URL, progress: @escaping Progress = { _ in }) async throws -> ResolvedPatchResources {
        try await resolve(app: app, bundledResources: bundledResources, transport: .live, progress: progress)
    }

    /// The injected transport keeps the complete resolver testable without the network or a user's app.
    static func resolve(app: URL, bundledResources: URL, transport: Transport, progress: @escaping Progress = { _ in }) async throws -> ResolvedPatchResources {
        try Task.checkCancellation()
        await progress(.init(stage: "Checking PhotoCraft…"))
        let infoURL = app.appendingPathComponent("Contents/Info.plist")
        let infoData = try boundedData(infoURL, maximum: 1 << 20)
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == "ai.storyteller.photocraft",
              info["CFBundleExecutable"] as? String == "PhotoCraft",
              info["PluginCraftInPlacePatch"] == nil,
              let version = info["CFBundleShortVersionString"] as? String, versionParts(version) != nil else {
            throw PatchResolutionFailure("Choose an unmodified official PhotoCraft.app. Restore PluginCraft first if this copy is already patched.")
        }
        try transport.verifyOfficial(app)
        let fingerprint = try sha256(app.appendingPathComponent("Contents/MacOS/PhotoCraft"))
        try Task.checkCancellation()
        if let manifest = try? readManifest(bundledResources), manifest.stockVersion == version, manifest.stockExecutableSHA256 == fingerprint {
            try validateResources(bundledResources, version: version, fingerprint: fingerprint, transport: transport)
            try Task.checkCancellation()
            return .init(resources: bundledResources, releaseTag: nil, temporaryDirectory: nil)
        }

        await progress(.init(stage: "Finding support for PhotoCraft \(version)…"))
        var candidates: [Candidate] = []
        var seenURLs: Set<URL> = []
        for page in 1...10 {
            try Task.checkCancellation()
            let url = URL(string: "https://api.github.com/repos/jawaddepp/PluginCraft/releases?per_page=100&page=\(page)")!
            let data: Data
            do { data = try await transport.metadata(url) }
            catch { throw friendlyNetworkError(error) }
            try Task.checkCancellation()
            guard data.count <= 8 << 20 else { throw PatchResolutionFailure("GitHub's release list exceeded the download limit. Try again later.") }
            let releases: [Release]
            do { releases = try JSONDecoder().decode([Release].self, from: data) }
            catch { throw PatchResolutionFailure("GitHub returned an unreadable release list. Try again later.") }
            guard releases.count <= 100 else { throw PatchResolutionFailure("GitHub returned an unsupported release list.") }
            for release in releases where !release.draft && !release.prerelease && release.published_at != nil {
                let suffix = "-PhotoCraft-\(version)-Patch-arm64.zip"
                for asset in release.assets where asset.state == "uploaded" {
                    let pluginString: String
                    if asset.name.hasPrefix("PluginCraft-v") && asset.name.hasSuffix(suffix) {
                        pluginString = String(asset.name.dropFirst(13).dropLast(suffix.count))
                    } else if version == "0.23.1", release.tag_name == "v0.4.13", asset.name == "PluginCraft-v0.4.13-PhotoCraft-Patch-arm64.zip" {
                        // The published v0.4.13 archive predates version-qualified asset names.
                        pluginString = "0.4.13"
                    } else { continue }
                    guard let pluginVersion = versionParts(pluginString), acceptedTag(release.tag_name, plugin: pluginString, photocraft: version) else { continue }
                    let expectedURL = URL(string: "https://github.com/jawaddepp/PluginCraft/releases/download/\(release.tag_name)/\(asset.name)")!
                    guard asset.size > 0, asset.size <= 384 << 20, let digest = asset.digest,
                          digest.hasPrefix("sha256:"), validDigest(String(digest.dropFirst(7))),
                          let url = URL(string: asset.browser_download_url), url == expectedURL,
                          seenURLs.insert(url).inserted else { continue }
                    candidates.append(.init(tag: release.tag_name, version: pluginVersion, order: candidates.count, url: url, size: asset.size, digest: String(digest.dropFirst(7))))
                }
            }
            if releases.count < 100 { break }
        }
        try Task.checkCancellation()
        candidates.sort { $0.version == $1.version ? $0.order < $1.order : $1.version.lexicographicallyPrecedes($0.version) }
        guard !candidates.isEmpty else { throw notQualified(version) }
        let temporary = try transport.temporaryDirectory()
        var retained = false
        defer { if !retained { try? FileManager.default.removeItem(at: temporary) } }
        var attemptedBytes: Int64 = 0
        // A vendor can rebuild the same version. Check other qualified builds, but bound total traffic.
        for (index, candidate) in candidates.prefix(8).enumerated() {
            guard attemptedBytes <= (1 << 30) - candidate.size else { break }
            attemptedBytes += candidate.size
            try Task.checkCancellation()
            let archive = temporary.appendingPathComponent("payload-\(index).zip")
            let relay = PatchDownloadProgressRelay(total: candidate.size, callback: progress)
            await progress(.init(stage: "Downloading support for PhotoCraft \(version)…", completedBytes: 0, totalBytes: candidate.size))
            do {
                try await transport.download(candidate.url, archive, candidate.size) { bytes in
                    Task { await relay.report(bytes) }
                }
            } catch {
                await relay.finish()
                throw friendlyNetworkError(error)
            }
            await relay.finish()
            try Task.checkCancellation()
            await progress(.init(stage: "Verifying downloaded support…"))
            let size = try regularSize(archive)
            guard size == candidate.size, try sha256(archive) == candidate.digest else {
                throw PatchResolutionFailure("The downloaded support package failed verification. Nothing was changed. Try again.")
            }
            let destination = temporary.appendingPathComponent("resources-\(index)", isDirectory: true)
            try PatchResourceArchive(archive).extractResources(to: destination)
            let manifest = try readManifest(destination)
            guard manifest.stockVersion == version else { throw PatchResolutionFailure("The downloaded support package names a different PhotoCraft version.") }
            if manifest.stockExecutableSHA256 != fingerprint {
                try FileManager.default.removeItem(at: destination)
                try FileManager.default.removeItem(at: archive)
                continue
            }
            try validateResources(destination, version: version, fingerprint: fingerprint, transport: transport)
            try Task.checkCancellation()
            retained = true
            return .init(resources: destination, releaseTag: candidate.tag, temporaryDirectory: temporary)
        }
        throw notQualified(version)
    }

    private static func notQualified(_ version: String) -> PatchResolutionFailure {
        .init("Verified PluginCraft support is not available for this exact PhotoCraft \(version) build yet. Nothing was changed. Try again after support has been published.")
    }

    /// Shared by the resolver and the installer so both accept exactly the same manifests.
    static func readManifest(_ resources: URL) throws -> Manifest {
        let manifest: Manifest
        do { manifest = try JSONDecoder().decode(Manifest.self, from: boundedData(resources.appendingPathComponent("PatchManifest.json"), maximum: 64 << 10)) }
        catch let error as PatchResolutionFailure { throw error }
        catch { throw PatchResolutionFailure("This support package has an unreadable or unsupported manifest.") }
        guard [1, 2].contains(manifest.formatVersion), manifest.architecture == "arm64", versionParts(manifest.stockVersion) != nil,
              validDigest(manifest.stockExecutableSHA256), validDigest(manifest.patchedExecutableSHA256) else {
            throw PatchResolutionFailure("This support package requires a newer PluginCraft patcher.")
        }
        switch (manifest.formatVersion, manifest.patchedExecutableSize) {
        case (1, nil): break
        case (2, let size?) where size > 0 && size <= PatchPayload.maximumExecutableSize: break
        default: throw PatchResolutionFailure("This support package declares an invalid patched executable size.")
        }
        return manifest
    }

    private static func validateResources(_ resources: URL, version: String, fingerprint: String, transport: Transport) throws {
        let manifest = try readManifest(resources)
        guard manifest.stockVersion == version, manifest.stockExecutableSHA256 == fingerprint else { throw notQualified(version) }
        let payload = manifest.payloadName
        let allowed = Set(["PatchManifest.json", payload, "libPluginCraftHost.dylib", "PluginCraftLaunch", "LICENSE-PluginCraft", "PanelRuntime"])
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: resources.path))
        guard names == allowed else { throw PatchResolutionFailure("The support package has missing or unexpected resources.") }
        for name in allowed where name != "PanelRuntime" {
            let size = try regularSize(resources.appendingPathComponent(name))
            let limit: Int64 = name == payload ? PatchPayload.maximumPayloadSize : name == "libPluginCraftHost.dylib" ? 64 << 20 : 8 << 20
            guard size > 0, size <= limit else { throw PatchResolutionFailure("A support resource is empty or exceeds its size limit.") }
        }
        try PatchPayload.checkHeader(resources.appendingPathComponent(payload), manifest: manifest)
        guard let launcher = String(data: try boundedData(resources.appendingPathComponent("PluginCraftLaunch"), maximum: 64 << 10), encoding: .utf8),
              launcher.hasPrefix("#!/bin/sh\n") else {
            throw PatchResolutionFailure("The support package has an invalid patch or launcher.")
        }
        let runtime = resources.appendingPathComponent("PanelRuntime", isDirectory: true)
        var status = stat()
        guard lstat(runtime.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { throw PatchResolutionFailure("The support package has no valid panel runtime.") }
        let scripts = try FileManager.default.contentsOfDirectory(atPath: runtime.path)
        guard (3...64).contains(scripts.count), Set(["bootstrap.js", "photoshop.js", "uxp.js"]).isSubset(of: Set(scripts)) else {
            throw PatchResolutionFailure("The support package has an incomplete panel runtime.")
        }
        for script in scripts {
            guard safeScriptName(script), (1...8 << 20).contains(try regularSize(runtime.appendingPathComponent(script))) else {
                throw PatchResolutionFailure("The support package has an invalid panel script.")
            }
        }
        try transport.verifyLibrary(resources.appendingPathComponent("libPluginCraftHost.dylib"))
    }

    static func safeScriptName(_ name: String) -> Bool {
        name.hasSuffix(".js") && name.utf8.count <= 128 && name.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    private static func versionParts(_ string: String) -> [Int]? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.count <= 6 && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let values = parts.compactMap { Int($0) }
        return values.count == 3 ? values : nil
    }

    private static func acceptedTag(_ tag: String, plugin: String, photocraft: String) -> Bool {
        if tag == "v" + plugin { return true }
        let prefix = "compat-photocraft-\(photocraft)-plugincraft-\(plugin)-"
        guard tag.hasPrefix(prefix) else { return false }
        return validDigest(String(tag.dropFirst(prefix.count)))
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func sha256(_ file: URL) throws -> String {
        let handle = try regularFile(file)
        defer { try? handle.close() }
        var hash = SHA256()
        // Drain each autoreleased chunk; otherwise the whole file stays resident until the task ends.
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
            try Task.checkCancellation()
            hash.update(data: chunk)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func boundedData(_ file: URL, maximum: Int) throws -> Data {
        let handle = try regularFile(file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maximum + 1), !data.isEmpty, data.count <= maximum else {
            throw PatchResolutionFailure("A support metadata file is empty or exceeds its size limit.")
        }
        return data
    }

    fileprivate static func regularFile(_ file: URL) throws -> FileHandle {
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PatchResolutionFailure("A required support file could not be opened.") }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size >= 0, status.st_size <= 1 << 30 else {
            Darwin.close(fd)
            throw PatchResolutionFailure("A required support file is not a supported regular file.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func regularSize(_ file: URL) throws -> Int64 {
        let handle = try regularFile(file)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0 else { throw PatchResolutionFailure("A support file could not be inspected.") }
        return status.st_size
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plugincraft-support-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    private static func verifySignature(_ file: URL, requirement: String?) throws {
        try runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict"] + (requirement.map { ["-R", $0] } ?? []) + [file.path])
    }

    private static func runTool(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw PatchResolutionFailure("The app or support library failed signature verification. Nothing was changed.") }
    }

    private static func friendlyNetworkError(_ error: Error) -> Error {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return CancellationError() }
        if let network = error as? URLError {
            switch network.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .timedOut:
                return PatchResolutionFailure("PluginCraft could not download support. Check your internet connection and try again. Nothing was changed.")
            default: break
            }
        }
        return error
    }
}

/// Executable payloads. Format 2 is one RFC 1952 gzip member, as `/usr/bin/gzip -n -9 -c` writes
/// it: no name, comment, extra field or header CRC. https://www.rfc-editor.org/rfc/rfc1952
/// zlib checks the member's CRC-32 and ISIZE trailer (https://zlib.net/manual.html, inflateInit2);
/// this decoder adds the exact declared size, the SHA-256 and end of file after the only member.
enum PatchPayload {
    static let bsdiffName = "PhotoCraft.bsdiff"
    static let gzipName = "PhotoCraft.gz"
    static let maximumExecutableSize: Int64 = 1 << 30
    static let maximumPayloadSize: Int64 = 512 << 20
    private static let chunk = 64 << 10

    /// Deflate stores incompressible data with a few bytes per block, so a genuine member is never
    /// much larger than its output. This bound is far above zlib's compressBound plus the gzip wrapper.
    static func maximumGzipSize(executableSize: Int64) -> Int64 {
        min(maximumPayloadSize, executableSize + (executableSize >> 10) + (1 << 16))
    }

    /// A cheap preflight before any copy of the app is made. Apply still decodes and verifies everything.
    static func checkHeader(_ payload: URL, manifest: PatchResolver.Manifest) throws {
        let handle = try PatchResolver.regularFile(payload)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0, status.st_size > 0, status.st_size <= maximumPayloadSize else { throw damaged() }
        switch (manifest.formatVersion, manifest.patchedExecutableSize) {
        case (1, nil):
            guard try handle.read(upToCount: 8) == Data("BSDIFF40".utf8) else { throw damaged() }
        case (2, let size?) where size > 0 && size <= maximumExecutableSize:
            // 10-byte header + at least an empty final block + 8-byte trailer.
            guard status.st_size >= 20, status.st_size <= maximumGzipSize(executableSize: size),
                  let header = try handle.read(upToCount: 4), header == Data([0x1f, 0x8b, 0x08, 0x00]) else { throw damaged() }
        default:
            throw damaged()
        }
    }

    /// Streams one gzip member into a new private file. Memory stays at two fixed 64 KiB buffers
    /// plus zlib's 32 KiB window, whatever the input claims. On any failure the new file is removed;
    /// an existing path or link at `destination` is never opened, followed or removed.
    static func inflateGzip(_ source: URL, to destination: URL, expectedSize: Int64, expectedSHA256: String) throws {
        guard expectedSize > 0, expectedSize <= maximumExecutableSize else { throw damaged() }
        let input = try PatchResolver.regularFile(source)
        defer { try? input.close() }
        var status = stat()
        guard fstat(input.fileDescriptor, &status) == 0, status.st_size >= 20,
              status.st_size <= maximumGzipSize(executableSize: expectedSize) else { throw damaged() }
        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw PatchResolutionFailure("The patched executable could not be staged. Nothing was changed.") }
        var complete = false
        defer {
            Darwin.close(fd)
            if !complete { Darwin.unlink(destination.path) }
        }
        let inputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        let outputBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { inputBuffer.deallocate(); outputBuffer.deallocate() }
        var stream = z_stream()
        // 16 + MAX_WBITS: gzip wrapper only (no zlib or raw stream), with trailer verification.
        guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw damaged() }
        defer { inflateEnd(&stream) }
        var produced: Int64 = 0, hash = SHA256(), ended = false, first = true
        while !ended {
            try Task.checkCancellation()
            let count = try readSome(input.fileDescriptor, inputBuffer)
            guard count > 0 else { throw damaged() } // End of file inside the member.
            if first {
                // zlib accepts optional header fields; the builder never writes them.
                guard count >= 4, inputBuffer[0] == 0x1f, inputBuffer[1] == 0x8b, inputBuffer[2] == 0x08, inputBuffer[3] == 0 else { throw damaged() }
                first = false
            }
            stream.next_in = inputBuffer
            stream.avail_in = UInt32(count)
            repeat {
                stream.next_out = outputBuffer
                stream.avail_out = UInt32(chunk)
                let result = zlib.inflate(&stream, Z_NO_FLUSH)
                let size = chunk - Int(stream.avail_out)
                // Z_BUF_ERROR with nothing produced and all input used means zlib needs more input.
                if result == Z_BUF_ERROR, size == 0, stream.avail_in == 0 { break }
                guard result == Z_OK || result == Z_STREAM_END, Int64(size) <= expectedSize - produced else { throw damaged() }
                if size > 0 {
                    try writeAll(fd, outputBuffer, size)
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: outputBuffer, count: size))
                    produced += Int64(size)
                }
                if result == Z_STREAM_END { ended = true; break }
            } while stream.avail_in > 0 || stream.avail_out == 0
        }
        // A second member or any trailing byte is not part of the verified format.
        guard stream.avail_in == 0, try readSome(input.fileDescriptor, inputBuffer) == 0 else { throw damaged() }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard produced == expectedSize, digest == expectedSHA256 else { throw damaged() }
        guard fsync(fd) == 0 else { throw PatchResolutionFailure("The patched executable could not be saved. Nothing was changed.") }
        complete = true
    }

    private static func readSome(_ fd: Int32, _ buffer: UnsafeMutablePointer<UInt8>) throws -> Int {
        while true {
            let count = Darwin.read(fd, buffer, chunk)
            if count >= 0 { return count }
            guard errno == EINTR else { throw damaged() }
        }
    }

    private static func writeAll(_ fd: Int32, _ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) throws {
        var written = 0
        while written < count {
            let result = Darwin.write(fd, buffer + written, count - written)
            if result > 0 { written += result; continue }
            guard result < 0, errno == EINTR else { throw PatchResolutionFailure("The patched executable could not be saved. Nothing was changed.") }
        }
    }

    private static func damaged() -> PatchResolutionFailure {
        .init("The PhotoCraft payload is damaged, incomplete, or does not match its verified fingerprint. Nothing was changed.")
    }
}

actor PatchDownloadProgressRelay {
    let total: Int64
    let callback: PatchResolver.Progress
    var active = true
    var last: Int64 = -1
    private var pending: Int64?
    private var running = false
    private var drains: [CheckedContinuation<Void, Never>] = []
    init(total: Int64, callback: @escaping PatchResolver.Progress) { self.total = total; self.callback = callback }
    func report(_ bytes: Int64) async {
        guard active, bytes >= last else { return }
        last = bytes
        pending = bytes
        guard !running else { return }
        running = true
        while active, let value = pending {
            pending = nil
            await callback(.init(stage: "Downloading support…", completedBytes: value, totalBytes: total))
        }
        running = false
        let waiting = drains
        drains.removeAll()
        for waiter in waiting { waiter.resume() }
    }
    func finish() async {
        active = false
        pending = nil
        guard running else { return }
        await withCheckedContinuation { drains.append($0) }
    }
}

enum PatchHTTP {
    static func load(_ url: URL, destination: URL, maximum: Int64, expected: Int64?, metadata: Bool,
                     progress: @escaping @Sendable (Int64) -> Void = { _ in }, configuration: URLSessionConfiguration? = nil) async throws {
        try Task.checkCancellation()
        let transfer = Transfer(destination: destination, maximum: maximum, expected: expected, metadata: metadata, progress: progress, configuration: configuration)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in transfer.start(url, continuation: continuation) }
        } onCancel: { transfer.cancel() }
    }

    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let destination: URL
        private let maximum: Int64
        private let expected: Int64?
        private let metadata: Bool
        private let progress: @Sendable (Int64) -> Void
        private let configuration: URLSessionConfiguration?
        private var handle: FileHandle?
        private var continuation: CheckedContinuation<Void, Error>?
        private var task: URLSessionDataTask?
        private var session: URLSession?
        private var cancelled = false
        private var failure: Error?
        private var count: Int64 = 0
        private var redirects = 0

        init(destination: URL, maximum: Int64, expected: Int64?, metadata: Bool, progress: @escaping @Sendable (Int64) -> Void, configuration: URLSessionConfiguration?) {
            self.destination = destination; self.maximum = maximum; self.expected = expected; self.metadata = metadata; self.progress = progress; self.configuration = configuration
        }

        func start(_ url: URL, continuation: CheckedContinuation<Void, Error>) {
            do {
                guard allowed(url, redirect: false) else { throw PatchResolutionFailure("The support download URL is not trusted.") }
                let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                guard fd >= 0 else { throw PatchResolutionFailure("The support download could not be staged.") }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                let configuration = self.configuration ?? URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 30
                configuration.timeoutIntervalForResource = metadata ? 60 : 600
                configuration.httpCookieStorage = nil
                configuration.httpShouldSetCookies = false
                configuration.urlCredentialStorage = nil
                configuration.urlCache = nil
                configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                var request = URLRequest(url: url)
                request.setValue("PluginCraft-Patcher", forHTTPHeaderField: "User-Agent")
                request.setValue(metadata ? "application/vnd.github+json" : "application/octet-stream", forHTTPHeaderField: "Accept")
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let task = session.dataTask(with: request)
                let shouldCancel = lock.withLock {
                    self.continuation = continuation; self.handle = file; self.session = session; self.task = task
                    return cancelled
                }
                if shouldCancel { task.cancel() }
                task.resume()
            } catch { continuation.resume(throwing: error) }
        }

        func cancel() {
            let current = lock.withLock { cancelled = true; return task }
            current?.cancel()
        }

        private func allowed(_ url: URL, redirect: Bool) -> Bool {
            guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, url.fragment == nil else { return false }
            if metadata {
                return url.host == "api.github.com" && url.path == "/repos/jawaddepp/PluginCraft/releases"
            }
            if url.host == "github.com" { return url.path.hasPrefix("/jawaddepp/PluginCraft/releases/download/") && url.query == nil }
            return redirect && ["release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host ?? "")
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            redirects += 1
            guard redirects <= 4, let url = request.url, allowed(url, redirect: true) else {
                failure = PatchResolutionFailure("The support download redirected to an untrusted location.")
                completionHandler(nil); task.cancel(); return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode
                failure = PatchResolutionFailure(status == 403 || status == 429
                    ? "GitHub is limiting support checks. Please try again later. Nothing was changed."
                    : "The support service could not complete the download. Please try again later. Nothing was changed.")
                completionHandler(.cancel); return
            }
            guard response.expectedContentLength <= maximum,
                  expected == nil || response.expectedContentLength < 0 || response.expectedContentLength == expected else {
                failure = PatchResolutionFailure("The support download has an unexpected size.")
                completionHandler(.cancel); return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            guard Int64(data.count) <= maximum - count else {
                failure = PatchResolutionFailure("The support download exceeded its size limit."); dataTask.cancel(); return
            }
            do {
                try handle?.write(contentsOf: data)
                let previous = count; count += Int64(data.count)
                if previous == 0 || count / (1 << 20) != previous / (1 << 20) { progress(count) }
            } catch { failure = error; dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let completion = lock.withLock { let value = continuation; continuation = nil; self.task = nil; self.session = nil; return (value, cancelled) }
            try? handle?.close(); handle = nil
            session.finishTasksAndInvalidate()
            let result = completion.1 ? CancellationError() : (failure ?? error)
            if let result { try? FileManager.default.removeItem(at: destination); completion.0?.resume(throwing: result) }
            else if expected != nil && count != expected { completion.0?.resume(throwing: PatchResolutionFailure("The support download ended before it was complete.")) }
            else { progress(count); completion.0?.resume() }
        }
    }
}

/// Preflight every archive entry, but extract only the data the in-place patch operation consumes.
struct PatchResourceArchive {
    private struct Member {
        let name: String
        let directory: Bool
        let method: Int
        let crc: UInt32
        let packed: Int
        let size: Int
        let payload: Int
    }
    private let file: FileHandle
    private let members: [Member]
    private static let prefix = "PhotoCraft PluginCraft Patcher.app/Contents/Resources/"

    init(_ archive: URL) throws {
        let fd = Darwin.open(archive.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.invalid() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, (22...384 << 20).contains(status.st_size) else { throw Self.invalid() }
        let length = Int(status.st_size), tailOffset = max(0, length - 65_557)
        let tail = try Self.read(file, offset: tailOffset, count: length - tailOffset)
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: { tail.u32($0) == 0x06054b50 && $0 + 22 + tail.u16($0 + 20) == tail.count }),
              tail.u16(end + 4) == 0, tail.u16(end + 6) == 0 else { throw Self.invalid() }
        let count = tail.u16(end + 10), size = tail.u32(end + 12), offset = tail.u32(end + 16)
        guard (1...512).contains(count), count == tail.u16(end + 8), (46...2 << 20).contains(size), offset + size == tailOffset + end else { throw Self.invalid() }
        let directory = try Self.read(file, offset: offset, count: size)
        var entries: [Member] = [], names: Set<String> = [], ranges: [Range<Int>] = []
        var position = 0, total: Int64 = 0
        for _ in 0..<count {
            guard position <= directory.count - 46, directory.u32(position) == 0x02014b50 else { throw Self.invalid() }
            let nameLength = directory.u16(position + 28), nameEnd = position + 46 + nameLength
            let next = nameEnd + directory.u16(position + 30) + directory.u16(position + 32)
            guard (1...1024).contains(nameLength), next <= directory.count, let name = String(data: directory[position + 46..<nameEnd], encoding: .utf8) else { throw Self.invalid() }
            let isDirectory = name.hasSuffix("/"), path = isDirectory ? String(name.dropLast()) : name
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.contains("\\"), !path.contains(":"), path.rangeOfCharacter(from: .controlCharacters) == nil,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  components.first == "PhotoCraft PluginCraft Patcher.app" || components.first == "__MACOSX",
                  names.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw Self.invalid() }
            let flags = directory.u16(position + 8), method = directory.u16(position + 10), platform = directory[position + 5]
            let type = (directory.u32(position + 38) >> 16) & 0xf000, local = directory.u32(position + 42)
            let packed = directory.u32(position + 20), expanded = directory.u32(position + 24)
            total += Int64(expanded)
            guard flags & 0x2041 == 0, [0, 8].contains(method), directory.u16(position + 34) == 0,
                  platform != 3 || [0, 0x4000, 0x8000].contains(type), platform != 3 || type == 0 || isDirectory == (type == 0x4000),
                  local <= offset - 30, expanded <= 512 << 20, total <= 1 << 30 else { throw Self.invalid() }
            let header = try Self.read(file, offset: local, count: 30)
            let start = local + 30 + header.u16(26) + header.u16(28), end = start + packed
            guard header.u32(0) == 0x04034b50, header.u16(6) == flags, header.u16(8) == method,
                  header.u16(26) == nameLength, end <= offset,
                  try Self.read(file, offset: local + 30, count: nameLength) == Data(name.utf8),
                  flags & 8 != 0 || (header.u32(14) == directory.u32(position + 16) && header.u32(18) == packed && header.u32(22) == expanded),
                  !ranges.contains(where: { $0.overlaps(local..<end) }) else { throw Self.invalid() }
            ranges.append(local..<end)
            entries.append(.init(name: path, directory: isDirectory, method: method, crc: UInt32(directory.u32(position + 16)), packed: packed, size: expanded, payload: start))
            position = next
        }
        guard position == directory.count else { throw Self.invalid() }
        // Reject a regular file that would be treated as a directory by another member.
        let regularNames = Set(entries.filter { !$0.directory }.map { $0.name.precomposedStringWithCanonicalMapping.lowercased() })
        for entry in entries {
            let components = entry.name.split(separator: "/")
            for prefix in 1..<components.count {
                guard !regularNames.contains(components.prefix(prefix).joined(separator: "/").precomposedStringWithCanonicalMapping.lowercased()) else { throw Self.invalid() }
            }
        }
        self.file = file; self.members = entries
    }

    func extractResources(to destination: URL) throws {
        let fixed = Set(["PatchManifest.json", "libPluginCraftHost.dylib", "PluginCraftLaunch", "LICENSE-PluginCraft"])
        // Exactly one executable payload. Validation later accepts only the one the manifest's format names.
        let payloads = Set([PatchPayload.bsdiffName, PatchPayload.gzipName])
        var chosen: [(Member, String)] = []
        for member in members where !member.directory && member.name.hasPrefix(Self.prefix) {
            // Older ditto archives keep AppleDouble metadata beside the original file.
            // Its path/type was preflighted above; it is never extracted or interpreted.
            if member.name.split(separator: "/").last?.hasPrefix("._") == true {
                guard member.size <= 1 << 20 else { throw Self.invalid() }
                continue
            }
            let relative = String(member.name.dropFirst(Self.prefix.count))
            if fixed.contains(relative) || payloads.contains(relative) { chosen.append((member, relative)); continue }
            if relative.hasPrefix("PanelRuntime/") && PatchResolver.safeScriptName(String(relative.dropFirst(13))) {
                chosen.append((member, relative)); continue
            }
            throw Self.invalid()
        }
        let names = Set(chosen.map(\.1)), scripts = chosen.filter { $0.1.hasPrefix("PanelRuntime/") }
        guard fixed.isSubset(of: names), names.intersection(payloads).count == 1, (3...64).contains(scripts.count),
              Set(["PanelRuntime/bootstrap.js", "PanelRuntime/photoshop.js", "PanelRuntime/uxp.js"]).isSubset(of: names) else { throw Self.invalid() }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: destination.appendingPathComponent("PanelRuntime"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        for (member, relative) in chosen {
            try Task.checkCancellation()
            let maximum = payloads.contains(relative) ? Int(PatchPayload.maximumPayloadSize) : relative == "libPluginCraftHost.dylib" ? 64 << 20 : 8 << 20
            guard member.size > 0, member.size <= maximum else { throw Self.invalid() }
            try extract(member, to: destination.appendingPathComponent(relative))
        }
    }

    private func extract(_ member: Member, to destination: URL) throws {
        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Self.invalid() }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        try file.seek(toOffset: UInt64(member.payload))
        var remaining = member.packed, produced = 0, checksum: uLong = 0
        var stream = z_stream()
        if member.method == 8 {
            guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Self.invalid() }
        }
        defer { if member.method == 8 { inflateEnd(&stream) } }
        var ended = member.method == 0
        while remaining > 0 {
            try Task.checkCancellation()
            // Drain the autoreleased chunk now, or a large member stays resident until extraction ends.
            let input = try autoreleasepool { try file.read(upToCount: min(remaining, 64 << 10)) } ?? Data()
            guard !input.isEmpty else { throw Self.invalid() }
            remaining -= input.count
            if member.method == 0 {
                produced += input.count
                guard produced <= member.size else { throw Self.invalid() }
                checksum = input.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(input.count)) }
                try output.write(contentsOf: input)
            } else {
                try input.withUnsafeBytes { raw in
                    stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
                    stream.avail_in = UInt32(input.count)
                    repeat {
                        var buffer = [UInt8](repeating: 0, count: 64 << 10)
                        let before = stream.avail_in
                        let status = buffer.withUnsafeMutableBytes { bytes in
                            stream.next_out = bytes.bindMemory(to: UInt8.self).baseAddress
                            stream.avail_out = UInt32(bytes.count)
                            return zlib.inflate(&stream, Z_NO_FLUSH)
                        }
                        let size = buffer.count - Int(stream.avail_out)
                        produced += size
                        // A full output block can leave a drain attempt with no input. zlib
                        // then needs the next compressed chunk, rather than reporting corruption.
                        if status == Z_BUF_ERROR, before == 0, stream.avail_in == 0, size == 0, remaining > 0 { break }
                        guard produced <= member.size, status == Z_OK || status == Z_STREAM_END,
                              status == Z_STREAM_END || before != stream.avail_in || size > 0 else { throw Self.invalid() }
                        if size > 0 {
                            let data = Data(buffer.prefix(size))
                            checksum = data.withUnsafeBytes { crc32(checksum, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(size)) }
                            try output.write(contentsOf: data)
                        }
                        if status == Z_STREAM_END {
                            guard remaining == 0, stream.avail_in == 0 else { throw Self.invalid() }
                            ended = true; break
                        }
                    } while stream.avail_in > 0 || stream.avail_out == 0
                }
            }
        }
        guard ended, produced == member.size, UInt32(checksum) == member.crc else { throw Self.invalid() }
    }

    private static func read(_ file: FileHandle, offset: Int, count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else { throw invalid() }
        return data
    }
    private static func invalid() -> PatchResolutionFailure { .init("The support archive is damaged, incomplete, or contains unsupported files. Nothing was changed.") }
}

private extension Data {
    func u16(_ offset: Int) -> Int { Int(self[offset]) | (Int(self[offset + 1]) << 8) }
    func u32(_ offset: Int) -> Int { u16(offset) | (u16(offset + 2) << 16) }
}
