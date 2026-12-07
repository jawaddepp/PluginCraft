import CryptoKit
import Foundation
import zlib

// All bundle/archive bytes are generated here from original synthetic strings. No user files,
// third-party packages, licence keys, or downloaded executable are used by this offline suite.
private struct SmokeFailure: Error { let message: String }
private func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw SmokeFailure(message: message) }
}
private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

private struct ZipEntry {
    var name: String
    var bytes: Data
    var mode: UInt32 = 0o100644
    var flags: UInt16 = 0
    var compressed = false
    var crcAdjustment: UInt32 = 0
    var sizeOverride: UInt32?
    var localMethodOverride: UInt16?
    var packedOverride: Data?
}

private extension Data {
    mutating func le16(_ value: UInt16) { append(UInt8(value & 255)); append(UInt8(value >> 8)) }
    mutating func le32(_ value: UInt32) { le16(UInt16(value & 65535)); le16(UInt16(value >> 16)) }
}

private func rawDeflate(_ data: Data, finish: Bool = true) throws -> Data {
    var stream = z_stream()
    guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw SmokeFailure(message: "Own ZIP fixture compressor could not start")
    }
    defer { deflateEnd(&stream) }
    var output = Data(count: Int(compressBound(UInt(data.count))))
    let status = data.withUnsafeBytes { input in output.withUnsafeMutableBytes { buffer in
        stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress); stream.avail_in = UInt32(input.count)
        stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress; stream.avail_out = UInt32(buffer.count)
        return deflate(&stream, finish ? Z_FINISH : Z_FULL_FLUSH)
    } }
    try require(status == (finish ? Z_STREAM_END : Z_OK), "Own ZIP fixture did not finish")
    output.count = Int(stream.total_out)
    return output
}

/// One gzip member from our own bytes, written like `gzip -n`: no name, time stamp or extra fields.
private func gzip(_ data: Data) throws -> Data {
    var stream = z_stream()
    guard deflateInit2_(&stream, 9, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw SmokeFailure(message: "Own gzip fixture compressor could not start")
    }
    defer { deflateEnd(&stream) }
    var output = Data(count: Int(deflateBound(&stream, UInt(data.count))))
    let status = data.withUnsafeBytes { input in output.withUnsafeMutableBytes { buffer in
        stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress); stream.avail_in = UInt32(input.count)
        stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress; stream.avail_out = UInt32(buffer.count)
        return deflate(&stream, Z_FINISH)
    } }
    try require(status == Z_STREAM_END, "Own gzip fixture did not finish")
    output.count = Int(stream.total_out)
    try require(output.prefix(4) == Data([0x1f, 0x8b, 0x08, 0x00]), "Own gzip fixture has optional header fields")
    return output
}

/// Streams `count` zero bytes into a gzip file without holding them in memory.
private func gzipZeros(_ count: Int, to file: URL) throws {
    var stream = z_stream()
    guard deflateInit2_(&stream, 9, Z_DEFLATED, 16 + MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
        throw SmokeFailure(message: "Own gzip stream could not start")
    }
    defer { deflateEnd(&stream) }
    FileManager.default.createFile(atPath: file.path, contents: nil)
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    let zeros = [UInt8](repeating: 0, count: 1 << 20)
    var output = [UInt8](repeating: 0, count: 1 << 16), remaining = count
    repeat {
        let take = min(remaining, zeros.count); remaining -= take
        try zeros.withUnsafeBufferPointer { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress); stream.avail_in = UInt32(take)
            repeat {
                let produced = output.withUnsafeMutableBufferPointer { buffer -> Int in
                    stream.next_out = buffer.baseAddress; stream.avail_out = UInt32(buffer.count)
                    _ = deflate(&stream, remaining == 0 ? Z_FINISH : Z_NO_FLUSH)
                    return buffer.count - Int(stream.avail_out)
                }
                try handle.write(contentsOf: Data(output.prefix(produced)))
            } while stream.avail_out == 0
        }
    } while remaining > 0
}

/// Peak resident memory of this process so far, in bytes (Darwin reports bytes).
private func peakResidentBytes() -> Int {
    var usage = rusage(); getrusage(RUSAGE_SELF, &usage); return usage.ru_maxrss
}

private func zip(_ entries: [ZipEntry]) throws -> Data {
    var output = Data(), directory = Data()
    for entry in entries {
        let offset = UInt32(output.count), name = Data(entry.name.utf8)
        let packed = try entry.packedOverride ?? (entry.compressed ? rawDeflate(entry.bytes) : entry.bytes)
        let method: UInt16 = entry.compressed ? 8 : 0
        let checksum = entry.bytes.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))) } ^ entry.crcAdjustment
        let size = entry.sizeOverride ?? UInt32(entry.bytes.count)
        output.le32(0x04034b50); output.le16(20); output.le16(entry.flags); output.le16(entry.localMethodOverride ?? method)
        output.le16(0); output.le16(0); output.le32(checksum); output.le32(UInt32(packed.count)); output.le32(size)
        output.le16(UInt16(name.count)); output.le16(0); output.append(name); output.append(packed)
        directory.le32(0x02014b50); directory.le16(0x0314); directory.le16(20); directory.le16(entry.flags); directory.le16(method)
        directory.le16(0); directory.le16(0); directory.le32(checksum); directory.le32(UInt32(packed.count)); directory.le32(size)
        directory.le16(UInt16(name.count)); directory.le16(0); directory.le16(0); directory.le16(0); directory.le16(0)
        directory.le32(entry.mode << 16); directory.le32(offset); directory.append(name)
    }
    let offset = UInt32(output.count); output.append(directory)
    output.le32(0x06054b50); output.le16(0); output.le16(0); output.le16(UInt16(entries.count)); output.le16(UInt16(entries.count))
    output.le32(UInt32(directory.count)); output.le32(offset); output.le16(0)
    return output
}

/// A nonfinal stored block ends exactly at a 64 KiB input/output boundary. The next
/// drain call legitimately returns Z_BUF_ERROR until another compressed chunk arrives.
/// The complete decoded file is our own slash-only JavaScript comment.
private func boundaryEntry() throws -> ZipEntry {
    for count in 1...40 {
        let prefix=Data(repeating:47,count:count), head=try rawDeflate(Data(repeating:47,count:count),finish:false)
        guard prefix.count-head.count == 5 else { continue }
        let storedCount=65_536-head.count-5
        var packed=head
        packed.append(0);packed.le16(UInt16(storedCount));packed.le16(~UInt16(storedCount))
        packed.append(Data(repeating:47,count:storedCount))
        packed.append(contentsOf:[1,0,0,255,255]) // Final empty stored block, RFC1951 section3.2.4.
        var bytes=prefix;bytes.append(Data(repeating:47,count:storedCount))
        return .init(name:Fixture.prefix+"PanelRuntime/boundary.js",bytes:bytes,compressed:true,packedOverride:packed)
    }
    throw SmokeFailure(message:"Could not generate the own deflate boundary fixture")
}

private actor FakeService {
    let pages: [Data]
    let assets: [URL: Data]
    var listed = 0, downloaded: [URL] = []
    var offline = false, cancelDownload = false
    init(pages: [Data], assets: [URL: Data]) { self.pages = pages; self.assets = assets }
    func metadata(_ url: URL) throws -> Data {
        listed += 1
        if offline { throw URLError(.notConnectedToInternet) }
        let page = Int(URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "page" }!.value!)!
        return pages.indices.contains(page - 1) ? pages[page - 1] : Data("[]".utf8)
    }
    func download(_ url: URL, _ destination: URL, _ size: Int64, _ progress: @Sendable (Int64) -> Void) throws {
        downloaded.append(url)
        guard let data = assets[url] else { throw SmokeFailure(message: "Resolver asked for an unlisted fixture") }
        try data.write(to: destination, options: .withoutOverwriting)
        progress(Int64(data.count))
        if cancelDownload { throw CancellationError() }
    }
    func setOffline() { offline = true }
    func setCancelDownload() { cancelDownload = true }
    func counts() -> (Int, [URL]) { (listed, downloaded) }
}

private final class HTTPScenario: @unchecked Sendable {
    enum Action: Sendable { case response(Int, Data, [String:String]), redirect(URL, Data), fail(URLError), hold(AsyncGate) }
    private let lock = NSLock()
    private var action: Action = .response(200,Data(),[:])
    private var requests = 0
    func set(_ value: Action) { lock.withLock { action=value;requests=0 } }
    func next() -> (Action, Int) { lock.withLock { requests += 1;return (action,requests) } }
    func count() -> Int { lock.withLock { requests } }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void,Never>] = []
    func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
    func open() { opened=true;let pending=waiters;waiters=[];for waiter in pending {waiter.resume()} }
}

private actor ProgressHistory {
    var stages: [String] = []
    func append(_ stage: String) { stages.append(stage) }
}

private final class FixtureURLProtocol: URLProtocol, @unchecked Sendable {
    static let scenario = HTTPScenario()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (action, index) = Self.scenario.next()
        switch action {
        case .hold(let started): Task { await started.open() }
        case .fail(let error): client?.urlProtocol(self,didFailWithError:error)
        case .response(let code,let body,let headers): respond(code,body,headers)
        case .redirect(let url,let body):
            if index == 1 {
                let response=HTTPURLResponse(url:request.url!,statusCode:302,httpVersion:"HTTP/1.1",headerFields:["Location":url.absoluteString])!
                client?.urlProtocol(self,wasRedirectedTo:URLRequest(url:url),redirectResponse:response)
            } else { respond(200,body,["Content-Length":String(body.count)]) }
        }
    }
    private func respond(_ code: Int, _ body: Data, _ headers: [String:String]) {
        let response=HTTPURLResponse(url:request.url!,statusCode:code,httpVersion:"HTTP/1.1",headerFields:headers)!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

private struct Fixture {
    static let prefix = "PhotoCraft PluginCraft Patcher.app/Contents/Resources/"
    let root: URL, app: URL, bundled: URL
    let source = Data("original synthetic PhotoCraft executable, never executed".utf8)
    /// Our own format 2 "patched executable": varied bytes plus a compressible run, never executed.
    let patched: Data = {
        var random: UInt32 = 0x9e3779b9, bytes = Data(repeating: 0x2f, count: 96 << 10)
        for _ in 0..<(320 << 10) {
            random ^= random << 13; random ^= random >> 17; random ^= random << 5
            bytes.append(UInt8(truncatingIfNeeded: random))
        }
        return bytes
    }()
    let version: String

    init(_ root: URL, version: String = "0.24.2") throws {
        self.root = root
        self.version = version
        app = root.appendingPathComponent("PhotoCraft.app", isDirectory: true)
        bundled = root.appendingPathComponent("bundled", isDirectory: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier":"ai.storyteller.photocraft", "CFBundleExecutable":"PhotoCraft", "CFBundleShortVersionString":version]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        try source.write(to: app.appendingPathComponent("Contents/MacOS/PhotoCraft"))
    }

    /// `format` picks the manifest and payload. `size` replaces the format 2 size field's JSON text,
    /// or adds one to format 1 (an empty string omits it); `payloads` replaces the payload resource names; `payload` its bytes.
    func entries(fingerprint: String? = nil, format: Int = 1, size: String? = nil, payloads: [String]? = nil, payload: Data? = nil) throws -> [ZipEntry] {
        let patchedSHA = format == 1 ? sha(Data("own patched fixture".utf8)) : sha(patched)
        let sizeText = size ?? (format == 1 ? nil : String(patched.count))
        let manifestText = "{\"formatVersion\":\(format),\"stockVersion\":\"\(version)\",\"stockExecutableSHA256\":\"\(fingerprint ?? sha(source))\",\"patchedExecutableSHA256\":\"\(patchedSHA)\""
            + (sizeText.flatMap { $0.isEmpty ? nil : ",\"patchedExecutableSize\":\($0)" } ?? "") + ",\"architecture\":\"arm64\"}"
        var random: UInt32 = 0x12345678
        var patch=Data("BSDIFF40".utf8)
        for _ in 0..<512 << 10 {
            random ^= random << 13;random ^= random >> 17;random ^= random << 5
            patch.append(UInt8(truncatingIfNeeded:random))
        }
        let payloadBytes = try payload ?? (format == 1 ? patch : gzip(patched))
        let names = payloads ?? [format == 1 ? "PhotoCraft.bsdiff" : "PhotoCraft.gz"]
        let files: [(String, Data)] = [("PatchManifest.json", Data(manifestText.utf8))] + names.map { ($0, payloadBytes) } + [
            ("libPluginCraftHost.dylib", Data("own synthetic library; signature verifier injected".utf8)),
            ("PluginCraftLaunch", Data("#!/bin/sh\n# Own launcher fixture, never executed\n".utf8)),
            ("LICENSE-PluginCraft", Data("Own generated fixture under the repository MIT licence".utf8)),
            ("PanelRuntime/bootstrap.js", Data("// Own bootstrap fixture\n".utf8)),
            ("PanelRuntime/photoshop.js", Data("// Own action fixture\n".utf8)),
            ("PanelRuntime/uxp.js", Data("// Own storage fixture\n".utf8)),
            ("PanelRuntime/future-controls.js", Data(repeating: 47, count: 200_000))
        ]
        return files.map { ZipEntry(name: Self.prefix + $0.0, bytes: $0.1, compressed: $0.0.hasSuffix(".js") || $0.0.hasPrefix("PhotoCraft.")) } + [try boundaryEntry(),
            ZipEntry(name:Self.prefix+"._PatchManifest.json",bytes:Data("Own ignored AppleDouble metadata".utf8)),
            ZipEntry(name:Self.prefix+"PanelRuntime/._bootstrap.js",bytes:Data("Own ignored AppleDouble metadata".utf8)),
            ZipEntry(name:"PhotoCraft PluginCraft Patcher.app/Contents/MacOS/PluginCraftPatcher",bytes:Data("This ignored executable must never be extracted or run".utf8)),
            ZipEntry(name:"__MACOSX/PhotoCraft PluginCraft Patcher.app/Contents/._Info.plist",bytes:Data("Own harmless ignored metadata".utf8))
        ]
    }

    func release(_ tag: String, archive: Data, pluginVersion: String? = nil, legacyName: Bool = false, url: URL? = nil, draft: Bool = false, prerelease: Bool = false, digest: String? = nil) -> (URL, [String: Any]) {
        let name = legacyName ? "PluginCraft-\(tag)-PhotoCraft-Patch-arm64.zip" : "PluginCraft-v\(pluginVersion ?? String(tag.dropFirst()))-PhotoCraft-\(version)-Patch-arm64.zip"
        let canonical = URL(string:"https://github.com/jawaddepp/PluginCraft/releases/download/\(tag)/\(name)")!
        let item: [String: Any] = ["tag_name":tag,"draft":draft,"prerelease":prerelease,"published_at":"2026-01-01T00:00:00Z","assets":[[
            "name":name,"browser_download_url":(url ?? canonical).absoluteString,"size":archive.count,"digest":digest ?? "sha256:" + sha(archive),"state":"uploaded"
        ]]]
        return (canonical, item)
    }

    func transport(_ service: FakeService, cancelAfterValidation: Bool = false) -> PatchResolver.Transport {
        .init(metadata: { try await service.metadata($0) }, download: { try await service.download($0,$1,$2,$3) }, verifyOfficial: { _ in },
              verifyLibrary: { library in
                  guard try Data(contentsOf: library) == Data("own synthetic library; signature verifier injected".utf8) else { throw SmokeFailure(message:"Unexpected own library") }
                  if cancelAfterValidation { withUnsafeCurrentTask { $0?.cancel() } }
              }, temporaryDirectory: {
                  let directory = root.appendingPathComponent("download-" + UUID().uuidString)
                  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
                  return directory
              })
    }

    func assertUntouched() throws {
        try require(try Data(contentsOf: app.appendingPathComponent("Contents/MacOS/PhotoCraft")) == source, "Resolution changed the original app")
        try require(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".PhotoCraft.app.plugincraft-backup").path), "Resolution created an app backup")
    }

    func assertNoDownloads() throws {
        try require(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix("download-") }, "Failed/cancelled resolution leaked its temporary data")
    }
}

@main
private enum PatchResolverSmoke {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("plugincraft-resolver-test-" + UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        // Runs first, while the process's peak memory is still low: decoding a 256 MiB
        // executable must keep memory far below the executable's size.
        let bomb = root.appendingPathComponent("bomb.gz"), large = root.appendingPathComponent("large-out")
        try gzipZeros(256 << 20, to: bomb)
        try require((try manager.attributesOfItem(atPath: bomb.path)[.size] as! Int) < 1 << 20, "Own expansion fixture is not small")
        var zeroHash = SHA256(); let zeroChunk = Data(count: 1 << 20)
        for _ in 0..<256 { zeroHash.update(data: zeroChunk) }
        let before = peakResidentBytes()
        try PatchPayload.inflateGzip(bomb, to: large, expectedSize: 256 << 20,
                                     expectedSHA256: zeroHash.finalize().map { String(format: "%02x", $0) }.joined())
        let growth = peakResidentBytes() - before
        try require(try manager.attributesOfItem(atPath: large.path)[.size] as! Int == 256 << 20, "Large decode produced the wrong size")
        try require(growth < 32 << 20, "Decoding 256 MiB raised peak memory by \(growth) bytes")
        try manager.removeItem(at: large)
        print("PASS gzip decode of 256 MiB raised peak memory by \(growth >> 10) KiB (from \(before >> 20) MiB)")
        let fixture = try Fixture(root)
        let entries = try fixture.entries(), good = try zip(entries)
        let old = fixture.release("v0.4.18", archive: good)
        let wrong = try zip(fixture.entries(fingerprint: sha(Data("a different official rebuild".utf8))))
        let newest = fixture.release("v0.4.19", archive: wrong)
        let draft = fixture.release("v9.0.0", archive: good, draft: true)
        let pre = fixture.release("v8.0.0", archive: good, prerelease: true)
        let foreign = fixture.release("v7.0.0", archive: good, url: URL(string:"https://example.invalid/malicious.zip")!)
        let unsigned = fixture.release("v6.0.0", archive: good, digest:"sha256:not-a-digest")
        let ambiguous = fixture.release("v0.4.13", archive: good, legacyName:true)
        let page = try JSONSerialization.data(withJSONObject:[old.1, draft.1, foreign.1, newest.1, pre.1, unsigned.1, ambiguous.1])
        let service = FakeService(pages:[page],assets:[old.0:good,newest.0:wrong])
        let history=ProgressHistory()
        let resolved = try await PatchResolver.resolve(app: fixture.app, bundledResources: fixture.bundled, transport:fixture.transport(service),progress:{ event in
            await Task.yield();await history.append(event.stage)
        })
        await Task.yield()
        try require(await history.stages.last?.contains("Verifying") == true,"Late download progress replaced verification after resolution")
        try require(resolved.releaseTag == "v0.4.18", "Resolver did not find the exact executable build after a mismatching newer payload")
        let counts = await service.counts()
        try require(counts.1 == [newest.0,old.0], "Resolver downloaded an untrusted, draft, prerelease, or unordered candidate")
        for entry in entries where entry.name.hasPrefix(Fixture.prefix) && !entry.name.split(separator:"/").last!.hasPrefix("._") {
            let relative = String(entry.name.dropFirst(Fixture.prefix.count))
            try require(try Data(contentsOf: resolved.resources.appendingPathComponent(relative)) == entry.bytes, "Stored/deflated data changed during extraction")
        }
        let files = manager.enumerator(at: resolved.temporaryDirectory!, includingPropertiesForKeys:nil)!.allObjects as! [URL]
        try require(files.allSatisfy { !$0.path.contains("MacOS") && !$0.path.contains("__MACOSX") && !$0.lastPathComponent.hasPrefix("._") }, "A downloaded executable or metadata was extracted")
        try fixture.assertUntouched()
        try manager.copyItem(at:resolved.resources,to:fixture.bundled)
        try manager.removeItem(at:resolved.temporaryDirectory!)
        print("PASS exact build selection, trusted release filtering, bounded resource-only extraction")

        let identity = sha(Data("Own complete source and stock metadata identity".utf8))
        let compatibility = fixture.release("compat-photocraft-0.24.2-plugincraft-0.4.20-"+identity,archive:good,pluginVersion:"0.4.20")
        let wrongTag = fixture.release("compat-photocraft-0.24.1-plugincraft-0.4.21-"+identity,archive:good,pluginVersion:"0.4.21")
        let truncatedIdentity = fixture.release("compat-photocraft-0.24.2-plugincraft-0.4.22-"+String(identity.prefix(12)),archive:good,pluginVersion:"0.4.22")
        let compatibilityService = FakeService(pages:[try JSONSerialization.data(withJSONObject:Array(repeating:draft.1,count:100)),
            try JSONSerialization.data(withJSONObject:[truncatedIdentity.1,wrongTag.1,compatibility.1])],assets:[compatibility.0:good])
        let future = try await PatchResolver.resolve(app:fixture.app,bundledResources:root.appendingPathComponent("absent"),transport:fixture.transport(compatibilityService))
        try require(future.releaseTag == compatibility.1["tag_name"] as? String,"Qualified automatic compatibility release was not found")
        try require(await compatibilityService.counts().0 == 2,"Historical support beyond the first catalogue page was not searched")
        try manager.removeItem(at:future.temporaryDirectory!)
        print("PASS automatic compatibility tags are matched to the asset's exact versions")

        let legacyFixture = try Fixture(root.appendingPathComponent("legacy"),version:"0.23.1")
        let legacyZIP = try zip(legacyFixture.entries())
        let legacyAsset = legacyFixture.release("v0.4.13",archive:legacyZIP,legacyName:true)
        let legacyService = FakeService(pages:[try JSONSerialization.data(withJSONObject:[legacyAsset.1])],assets:[legacyAsset.0:legacyZIP])
        let legacy = try await PatchResolver.resolve(app:legacyFixture.app,bundledResources:legacyFixture.bundled,transport:legacyFixture.transport(legacyService))
        try require(legacy.releaseTag == "v0.4.13","Published historical asset naming was not supported")
        try manager.removeItem(at:legacy.temporaryDirectory!);try legacyFixture.assertUntouched()
        print("PASS historical 0.23.1 archive naming remains limited to its qualified release")

        let offline = FakeService(pages:[],assets:[:]); await offline.setOffline()
        let local = try await PatchResolver.resolve(app:fixture.app,bundledResources:fixture.bundled,transport:fixture.transport(offline))
        try require(local.temporaryDirectory == nil && local.resources == fixture.bundled, "Bundled support did not work offline")
        try require(await offline.counts().0 == 0, "Bundled exact build unnecessarily contacted the network")
        print("PASS exact bundled payload works offline")

        let noBundle = root.appendingPathComponent("no-bundle")
        do {
            _ = try await PatchResolver.resolve(app:fixture.app,bundledResources:noBundle,transport:fixture.transport(offline))
            throw SmokeFailure(message:"Offline resolution reported success")
        } catch let error as PatchResolutionFailure { try require(error.localizedDescription.contains("internet"), "Offline failure lost its useful reason") }
        let unavailable = FakeService(pages:[Data("[]".utf8)],assets:[:])
        do {
            _ = try await PatchResolver.resolve(app:fixture.app,bundledResources:noBundle,transport:fixture.transport(unavailable))
            throw SmokeFailure(message:"Unqualified release reported success")
        } catch let error as PatchResolutionFailure { try require(error.localizedDescription.contains("not available"), "Unavailable support lost its reason") }
        let corrupted = FakeService(pages:[try JSONSerialization.data(withJSONObject:[old.1])],assets:[old.0:Data(repeating:0,count:good.count)])
        do {
            _ = try await PatchResolver.resolve(app:fixture.app,bundledResources:noBundle,transport:fixture.transport(corrupted))
            throw SmokeFailure(message:"Corrupted archive was accepted")
        } catch let error as PatchResolutionFailure { try require(error.localizedDescription.contains("verification"), "Digest mismatch lost its reason") }
        try fixture.assertUntouched();try fixture.assertNoDownloads()
        print("PASS offline, unavailable, and corrupted downloads leave the app untouched")

        let cancelled = FakeService(pages:[try JSONSerialization.data(withJSONObject:[old.1])],assets:[old.0:good]);await cancelled.setCancelDownload()
        do {
            _ = try await PatchResolver.resolve(app:fixture.app,bundledResources:noBundle,transport:fixture.transport(cancelled))
            throw SmokeFailure(message:"Cancelled download reported success")
        } catch is CancellationError { }
        let lateService = FakeService(pages:[try JSONSerialization.data(withJSONObject:[old.1])],assets:[old.0:good])
        let late = Task { try await PatchResolver.resolve(app:fixture.app,bundledResources:noBundle,transport:fixture.transport(lateService,cancelAfterValidation:true)) }
        do { _ = try await late.value;throw SmokeFailure(message:"Cancellation after validation returned a ready payload") }
        catch is CancellationError { }
        try fixture.assertUntouched();try fixture.assertNoDownloads()
        print("PASS cancellation during download and after validation removes temporary data")

        let progressStarted=AsyncGate(),progressRelease=AsyncGate(),progressHistory=ProgressHistory()
        let relay=PatchDownloadProgressRelay(total:10,callback:{ event in
            await progressStarted.open();await progressRelease.wait();await progressHistory.append(event.stage)
        })
        let report=Task {await relay.report(10)}
        await progressStarted.wait()
        let finish=Task {await relay.finish();await progressHistory.append("Verifying downloaded support…")}
        // Drive a callback which is already suspended at the UI boundary, then stop the relay.
        while await relay.active {await Task.yield()}
        await Task.yield();await progressRelease.open()
        await report.value;await finish.value
        try require(await progressHistory.stages.last?.contains("Verifying") == true,"Stopping the relay did not drain a pending UI callback")
        print("PASS verification drains pending asynchronous download progress")

        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[FixtureURLProtocol.self]
        let metadataURL=URL(string:"https://api.github.com/repos/jawaddepp/PluginCraft/releases?per_page=100&page=1")!
        let archiveURL=URL(string:"https://github.com/jawaddepp/PluginCraft/releases/download/v0.4.18/fixture.zip")!
        let responseBody=Data("own response".utf8)
        let httpFile=root.appendingPathComponent("http.bin")
        FixtureURLProtocol.scenario.set(.response(200,responseBody,["Content-Length":String(responseBody.count)]))
        try await PatchHTTP.load(metadataURL,destination:httpFile,maximum:100,expected:nil,metadata:true,configuration:configuration)
        try require(try Data(contentsOf:httpFile)==responseBody,"HTTP body was not preserved")
        try manager.removeItem(at:httpFile)
        for action in [HTTPScenario.Action.response(200,Data(repeating:1,count:100),[:]),.response(429,Data(),[:]),.response(200,responseBody,["Content-Length":"1000"])] {
            FixtureURLProtocol.scenario.set(action)
            do {
                try await PatchHTTP.load(metadataURL,destination:httpFile,maximum:16,expected:nil,metadata:true,configuration:configuration)
                throw SmokeFailure(message:"Rejected HTTP status/size was accepted")
            } catch is PatchResolutionFailure { }
            try require(!manager.fileExists(atPath:httpFile.path),"Failed HTTP transfer retained data")
        }
        FixtureURLProtocol.scenario.set(.redirect(URL(string:"https://example.invalid/payload")!,responseBody))
        do {
            try await PatchHTTP.load(archiveURL,destination:httpFile,maximum:100,expected:Int64(responseBody.count),metadata:false,configuration:configuration)
            throw SmokeFailure(message:"Foreign redirect was accepted")
        } catch is PatchResolutionFailure { }
        try require(FixtureURLProtocol.scenario.count()==1,"Untrusted redirect was followed")
        FixtureURLProtocol.scenario.set(.redirect(URL(string:"https://release-assets.githubusercontent.com/github-production-release-asset/own")!,responseBody))
        try await PatchHTTP.load(archiveURL,destination:httpFile,maximum:100,expected:Int64(responseBody.count),metadata:false,configuration:configuration)
        try require(try Data(contentsOf:httpFile)==responseBody,"Trusted release CDN redirect failed")
        try manager.removeItem(at:httpFile)
        FixtureURLProtocol.scenario.set(.fail(URLError(.timedOut)))
        do {
            try await PatchHTTP.load(metadataURL,destination:httpFile,maximum:100,expected:nil,metadata:true,configuration:configuration)
            throw SmokeFailure(message:"Failed HTTP transport reported success")
        } catch let error as URLError { try require(error.code == .timedOut,"Transport lost its causal error") }
        let started=AsyncGate()
        FixtureURLProtocol.scenario.set(.hold(started))
        let httpCancellation=Task {try await PatchHTTP.load(metadataURL,destination:httpFile,maximum:100,expected:nil,metadata:true,configuration:configuration)}
        await started.wait();httpCancellation.cancel()
        do {_ = try await httpCancellation.value;throw SmokeFailure(message:"URLSession cancellation reported success")}
        catch is CancellationError { }
        try require(!manager.fileExists(atPath:httpFile.path),"Cancelled URLSession retained its file")
        print("PASS URLSession size/status limits, trusted redirects, and causal transport errors")

        var hostile: [[ZipEntry]] = []
        hostile.append(entries + [ZipEntry(name:"__MACOSX/../../escape",bytes:Data([1]))])
        hostile.append(entries + [ZipEntry(name:"PhotoCraft PluginCraft Patcher.app/link",bytes:Data("/tmp".utf8),mode:0o120777)])
        hostile.append(entries + [ZipEntry(name:Fixture.prefix+"panelruntime/BOOTSTRAP.js",bytes:Data([1]))])
        hostile.append(entries + [ZipEntry(name:Fixture.prefix+"PanelRuntime",bytes:Data([1]))])
        var encrypted=entries;encrypted[0].flags=1;hostile.append(encrypted)
        var disagree=entries;disagree[0].localMethodOverride=8;hostile.append(disagree)
        var oversized=entries;oversized[0].sizeOverride=UInt32.max;hostile.append(oversized)
        var crc=entries;crc[0].crcAdjustment=1;hostile.append(crc)
        for (i,entries) in hostile.enumerated() {
            let archive=root.appendingPathComponent("hostile-\(i).zip");try zip(entries).write(to:archive)
            do {
                try PatchResourceArchive(archive).extractResources(to:root.appendingPathComponent("rejected-\(i)"))
                throw SmokeFailure(message:"Hostile archive \(i) was accepted")
            } catch is PatchResolutionFailure { }
        }
        for length in stride(from:0,to:good.count,by:max(1,good.count/80)) {
            let archive=root.appendingPathComponent("truncated.zip");try good.prefix(length).write(to:archive)
            do { _ = try PatchResourceArchive(archive);throw SmokeFailure(message:"Truncated archive was accepted") }
            catch is PatchResolutionFailure { }
        }
        print("PASS hostile ZIP paths/types/headers/sizes/CRC and bounded truncation sweep")

        // Format 2: the complete patched executable as one gzip member.
        let v2Root = root.appendingPathComponent("format2")
        let v2 = try Fixture(v2Root)
        let v2ZIP = try zip(v2.entries(format: 2)), v1ZIP = try zip(v2.entries())
        let v2New = v2.release("v0.4.21", archive: v2ZIP), v1Old = v2.release("v0.4.18", archive: v1ZIP)
        let v2Service = FakeService(pages:[try JSONSerialization.data(withJSONObject:[v1Old.1, v2New.1])], assets:[v2New.0:v2ZIP, v1Old.0:v1ZIP])
        let v2Resolved = try await PatchResolver.resolve(app:v2.app, bundledResources:v2.bundled, transport:v2.transport(v2Service))
        let v2Downloads = await v2Service.counts().1
        try require(v2Resolved.releaseTag == "v0.4.21" && v2Downloads == [v2New.0], "Newest exact format 2 support was not chosen")
        let v2Names = Set(try manager.contentsOfDirectory(atPath: v2Resolved.resources.path))
        try require(v2Names.contains("PhotoCraft.gz") && !v2Names.contains("PhotoCraft.bsdiff"), "Format 2 resources carry the wrong payload")
        let v2Manifest = try PatchResolver.readManifest(v2Resolved.resources)
        let decoded = v2Root.appendingPathComponent("decoded")
        try PatchPayload.inflateGzip(v2Resolved.resources.appendingPathComponent("PhotoCraft.gz"), to: decoded,
                                     expectedSize: v2Manifest.patchedExecutableSize!, expectedSHA256: v2Manifest.patchedExecutableSHA256)
        let decodedSize = try manager.attributesOfItem(atPath: decoded.path)[.size] as! Int
        try require(decodedSize == v2.patched.count && decodedSize > (try manager.attributesOfItem(atPath: v2Resolved.resources.appendingPathComponent("PhotoCraft.gz").path)[.size] as! Int),
                    "Decoded executable size differs from the original bytes or did not expand")
        try require(try Data(contentsOf: decoded) == v2.patched, "Format 2 decoding changed the executable")
        try manager.removeItem(at: decoded)
        try manager.copyItem(at: v2Resolved.resources, to: v2.bundled)
        try manager.removeItem(at: v2Resolved.temporaryDirectory!)
        let v2Offline = FakeService(pages:[], assets:[:]); await v2Offline.setOffline()
        let v2Local = try await PatchResolver.resolve(app:v2.app, bundledResources:v2.bundled, transport:v2.transport(v2Offline))
        try require(v2Local.resources == v2.bundled && v2Local.temporaryDirectory == nil, "Bundled format 2 support did not work offline")
        // A newer format 2 package for a different official rebuild must not hide an exact format 1 one.
        let v2Wrong = try zip(v2.entries(fingerprint: sha(Data("a different official rebuild".utf8)), format: 2))
        let v2Mismatch = v2.release("v0.4.22", archive: v2Wrong)
        let mixedService = FakeService(pages:[try JSONSerialization.data(withJSONObject:[v1Old.1, v2Mismatch.1])], assets:[v2Mismatch.0:v2Wrong, v1Old.0:v1ZIP])
        let mixed = try await PatchResolver.resolve(app:v2.app, bundledResources:root.appendingPathComponent("absent"), transport:v2.transport(mixedService))
        try require(mixed.releaseTag == "v0.4.18" && Set(try manager.contentsOfDirectory(atPath: mixed.resources.path)).contains("PhotoCraft.bsdiff"),
                    "Legacy format 1 support was not found after a mismatching format 2 package")
        try manager.removeItem(at: mixed.temporaryDirectory!)
        try v2.assertUntouched()
        print("PASS format 2 selection, offline bundle, exact decode, and format 1 fallback")

        // Invalid size fields and format/payload combinations fail during resolution.
        let notGzip = Data("this is not a gzip member".utf8) + Data(repeating: 0, count: 64)
        var namedHeader = try gzip(v2.patched); namedHeader[3] = 0x08 // FNAME set without a name.
        let malformed: [(String, [ZipEntry])] = [
            ("absent size", try v2.entries(format: 2, size: "")),
            ("null size", try v2.entries(format: 2, size: "null")),
            ("zero size", try v2.entries(format: 2, size: "0")),
            ("negative size", try v2.entries(format: 2, size: "-1")),
            ("size above 1 GiB", try v2.entries(format: 2, size: String((1 << 30) + 1))),
            ("Bool size", try v2.entries(format: 2, size: "true")),
            ("string size", try v2.entries(format: 2, size: "\"\(v2.patched.count)\"")),
            ("fractional size", try v2.entries(format: 2, size: "\(v2.patched.count).5")),
            ("exponent overflow", try v2.entries(format: 2, size: "1e30")),
            ("integer overflow", try v2.entries(format: 2, size: "99999999999999999999")),
            ("format 1 with size", try v2.entries(size: "1000")),
            ("unknown format", try v2.entries(format: 3)),
            ("format 2 with bsdiff payload", try v2.entries(format: 2, payloads: ["PhotoCraft.bsdiff"])),
            ("format 1 with gzip payload", try v2.entries(payloads: ["PhotoCraft.gz"], payload: try gzip(v2.patched))),
            ("both payloads", try v2.entries(format: 2, payloads: ["PhotoCraft.gz", "PhotoCraft.bsdiff"])),
            ("no payload", try v2.entries(format: 2, payloads: [])),
            ("not gzip", try v2.entries(format: 2, payload: notGzip)),
            ("optional gzip header field", try v2.entries(format: 2, payload: namedHeader)),
            ("payload far larger than declared size", try v2.entries(format: 2, size: "1000"))
        ]
        for (index, (label, entries)) in malformed.enumerated() {
            let archive = try zip(entries)
            let asset = v2.release("v0.5.\(index)", archive: archive)
            let service = FakeService(pages:[try JSONSerialization.data(withJSONObject:[asset.1])], assets:[asset.0:archive])
            do {
                _ = try await PatchResolver.resolve(app:v2.app, bundledResources:root.appendingPathComponent("absent"), transport:v2.transport(service))
                throw SmokeFailure(message: "Malformed format package was accepted: \(label)")
            } catch is PatchResolutionFailure { }
            try require(await service.counts().1 == [asset.0], "Malformed package \(label) was not downloaded and checked")
            try v2.assertUntouched(); try v2.assertNoDownloads()
        }
        print("PASS \(malformed.count) invalid size fields and format/payload combinations are rejected without changes")

        // The streaming decoder rejects every damaged member and removes its partial output.
        let member = try gzip(v2.patched), expected = sha(v2.patched)
        let hostileFile = v2Root.appendingPathComponent("hostile.gz"), output = v2Root.appendingPathComponent("hostile-out")
        func rejects(_ bytes: Data, size: Int64 = Int64(v2.patched.count), digest: String = expected, _ label: String) throws {
            try? manager.removeItem(at: hostileFile)
            try bytes.write(to: hostileFile)
            do {
                try PatchPayload.inflateGzip(hostileFile, to: output, expectedSize: size, expectedSHA256: digest)
                throw SmokeFailure(message: "Damaged gzip member was accepted: \(label)")
            } catch is PatchResolutionFailure { }
            try require(!manager.fileExists(atPath: output.path), "Rejected decode left partial output: \(label)")
        }
        for length in stride(from: 0, to: member.count, by: max(1, member.count / 60)) { try rejects(member.prefix(length), "truncated at \(length)") }
        try rejects(member.dropLast(), "missing final byte")
        for offset in [12, member.count / 3, member.count / 2, member.count - 20] {
            var corrupt = member; corrupt[offset] ^= 0x55; try rejects(corrupt, "corrupt byte \(offset)")
        }
        var badCRC = member; badCRC[member.count - 8] ^= 1; try rejects(badCRC, "CRC-32 trailer")
        var badLength = member; badLength[member.count - 4] ^= 1; try rejects(badLength, "ISIZE trailer")
        try rejects(member + Data([0]), "one trailing byte")
        try rejects(member + Data(repeating: 0, count: 70_000), "trailing zeros beyond one read")
        try rejects(member + (try gzip(Data("own second member".utf8))), "second member")
        // A member ending exactly at a 64 KiB read boundary: trailing data arrives only in the next read.
        var aligned: (Data, Data)?
        var noise: UInt32 = 0x2545f491, noiseBytes = Data()
        for _ in 0..<(2 << 16) { noise ^= noise << 13; noise ^= noise >> 17; noise ^= noise << 5; noiseBytes.append(UInt8(truncatingIfNeeded: noise)) }
        for length in stride(from: noiseBytes.count, to: noiseBytes.count - 4096, by: -1) {
            let candidate = try gzip(noiseBytes.prefix(length))
            if candidate.count % (64 << 10) == 0 { aligned = (Data(noiseBytes.prefix(length)), candidate); break }
        }
        guard let (alignedBytes, alignedMember) = aligned else { throw SmokeFailure(message: "Could not generate the own aligned gzip member") }
        let alignedOutput = v2Root.appendingPathComponent("aligned-out")
        try alignedMember.write(to: hostileFile, options: .atomic)
        try PatchPayload.inflateGzip(hostileFile, to: alignedOutput, expectedSize: Int64(alignedBytes.count), expectedSHA256: sha(alignedBytes))
        try require(try Data(contentsOf: alignedOutput) == alignedBytes, "Aligned member decoded incorrectly")
        try manager.removeItem(at: alignedOutput)
        try rejects(alignedMember + Data([0]), size: Int64(alignedBytes.count), digest: sha(alignedBytes), "trailing byte after a read boundary")
        try rejects(alignedMember + (try gzip(Data("own second member".utf8))), size: Int64(alignedBytes.count), digest: sha(alignedBytes), "second member after a read boundary")
        try rejects(member, size: Int64(v2.patched.count - 1), "output overruns declared size by one byte")
        try rejects(member, size: Int64(v2.patched.count + 1), "output shorter than declared size")
        try rejects(member, digest: sha(Data("another executable".utf8)), "SHA-256 mismatch")
        try rejects(namedHeader, "optional header field")
        try rejects(try rawDeflate(v2.patched), "raw deflate without gzip wrapper")
        // An existing link at the destination is neither followed, replaced, nor removed.
        let victim = v2Root.appendingPathComponent("victim")
        try Data("own victim".utf8).write(to: victim)
        try member.write(to: hostileFile, options: .atomic)
        try manager.createSymbolicLink(at: output, withDestinationURL: victim)
        do {
            try PatchPayload.inflateGzip(hostileFile, to: output, expectedSize: Int64(v2.patched.count), expectedSHA256: expected)
            throw SmokeFailure(message: "Decoder wrote through an existing link")
        } catch is PatchResolutionFailure { }
        try require(try manager.destinationOfSymbolicLink(atPath: output.path) == victim.path && (try Data(contentsOf: victim)) == Data("own victim".utf8),
                    "Decoder changed an existing destination")
        try manager.removeItem(at: output)
        // A small member that expands far past its declared size stops at the declared size.
        do {
            try PatchPayload.inflateGzip(bomb, to: output, expectedSize: 1 << 20, expectedSHA256: expected)
            throw SmokeFailure(message: "Expansion beyond the declared size was accepted")
        } catch is PatchResolutionFailure { }
        try require(!manager.fileExists(atPath: output.path), "Expansion rejection left partial output")
        print("PASS gzip decoder: truncation, corruption, CRC/ISIZE, trailing data, second member, size, digest, links, expansion")
        print("Patch resolver smoke passed")
    }
}
