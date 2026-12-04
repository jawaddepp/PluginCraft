#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

python3 - "$work" <<'PY'
import struct
import sys
import zlib
from pathlib import Path

work = Path(sys.argv[1])
def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))

for name, width in [('fixture.png', 20), ('oversized.png', 9000)]:
    header = struct.pack('>IIBBBBB', width, 2, 8, 6, 0, 0, 0)
    line = b'\x00' + b'\xff\x00\x00\xff' * width
    png = (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) +
           chunk(b'IDAT', zlib.compress(line * 2)) + chunk(b'IEND', b''))
    (work / name).write_bytes(png)

width, height = 1800, 900
header = struct.pack('>IIBBBBB', width, height, 8, 6, 0, 0, 0)
line = b'\x00' + b'\xff\x00\x00\xff' * (width // 2) + b'\x00\x00\x00\x00' * (width // 2)
(work / 'local-image.png').write_bytes(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', header) +
                                     chunk(b'IDAT', zlib.compress(line * height)) + chunk(b'IEND', b''))
(work / 'not-an-image.png').write_bytes(b'<html>Unavailable</html>')
PY

cat > "$work/main.swift" <<'SWIFT'
import Foundation
import ImageIO

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let manager = FileManager.default
let fixture = try Data(contentsOf: root.appendingPathComponent("fixture.png"))
let oversized = try Data(contentsOf: root.appendingPathComponent("oversized.png"))
let preview = PanelPreviewCache.Entry(data: fixture, contentType: "image/png")
let now = Date(timeIntervalSince1970: 2_000_000_000)
let expiration = now.addingTimeInterval(3600)
let authorization = "Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ0ZXN0LWFjY291bnQifQ.synthetic-signature"
let assetBase = "https://preview.example.invalid/"
let fingerprint = "package-fingerprint-for-synthetic-testing"
let mainDirectory = root.appendingPathComponent("main-cache")

func localPreview(_ name: String, length: Int? = nil) throws -> Data {
    let url = root.appendingPathComponent(name)
    let length = try length ?? url.resourceValues(forKeys: [.fileSizeKey]).fileSize!
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    return try PanelLocalPreview.make(file: file, length: length)
}

func key(_ path: String, fingerprint package: String = fingerprint, authorization credential: String = authorization)
    -> PanelPreviewCache.Key {
    PanelPreviewCache.Key(panelFingerprint: package, assetURL: assetBase + path, authorization: credential)
}

func read(_ cache: PanelPreviewCache, _ name: String, at offset: TimeInterval = 0) async -> Data? {
    await cache.read(key(name), now: now.addingTimeInterval(offset))?.data
}

func files(_ directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
}

if CommandLine.arguments.last == "reopen" {
    let reopened = await PanelPreviewCache(directory: mainDirectory).read(key("cover.png"), now: now)
    precondition(reopened?.data == fixture && reopened?.contentType == "image/png")
    print("A different process reused the persisted preview.")
    exit(0)
}

let local = try localPreview("local-image.png")
let localSource = CGImageSourceCreateWithData(local as CFData, nil)!
let localImage = CGImageSourceCreateImageAtIndex(localSource, 0, nil)!
precondition(localImage.width == 384 && localImage.height == 192)
precondition(localImage.bitsPerComponent == 8 && localImage.alphaInfo != .none)
precondition((try? localPreview("not-an-image.png")) == nil)
precondition((try? localPreview("fixture.png", length: fixture.count - 1)) == nil)
precondition((try? localPreview("fixture.png", length: 64 * 1_024 * 1_024 + 1)) == nil)
print("Local previews keep the aspect ratio and alpha at a bounded display size.")

let main = PanelPreviewCache(directory: mainDirectory)
let coverKey = key("cover.png")
let missing = await main.read(coverKey, now: now)
precondition(missing == nil)
await main.store(.init(data: fixture, contentType: "Image/PNG; charset=binary"), for: coverKey, expiresAt: expiration, now: now)
let entry = await main.read(coverKey, now: now)
precondition(entry?.data == fixture && entry?.contentType == "image/png")

let openedAgain = PanelPreviewCache(directory: mainDirectory)
let later = await openedAgain.read(coverKey, now: now.addingTimeInterval(1))
precondition(later?.data == fixture)
for other in [key("cover.png", authorization: "Bearer other-synthetic-account"),
              key("cover.png", fingerprint: "different-package"),
              key("cover.png?revision=2")] {
    precondition(other != coverKey)
    let isolated = await openedAgain.read(other, now: now)
    precondition(isolated == nil)
}

let cacheFiles = try files(mainDirectory)
precondition(cacheFiles.count == 1)
let record = try Data(contentsOf: cacheFiles[0])
for privateValue in [fingerprint, authorization, assetBase + "cover.png"] {
    precondition(record.range(of: Data(privateValue.utf8)) == nil)
    precondition(!cacheFiles[0].lastPathComponent.contains(privateValue))
}
let directoryMode = try manager.attributesOfItem(atPath: mainDirectory.path)[.posixPermissions] as? Int
let recordMode = try manager.attributesOfItem(atPath: cacheFiles[0].path)[.posixPermissions] as? Int
precondition(directoryMode == 0o700 && recordMode == 0o600)

let expirationCache = PanelPreviewCache(directory: root.appendingPathComponent("expiry"))
await expirationCache.store(preview, for: key("short"), expiresAt: expiration, now: now)
let fresh = await read(expirationCache, "short", at: 3599)
let expired = await read(expirationCache, "short", at: 3600)
precondition(fresh == fixture && expired == nil)
await expirationCache.store(preview, for: key("capped"), expiresAt: now.addingTimeInterval(172_800), now: now)
let withinCap = await read(expirationCache, "capped", at: 86_399)
let beyondCap = await read(expirationCache, "capped", at: 86_400)
precondition(withinCap == fixture && beyondCap == nil)

let countDirectory = root.appendingPathComponent("entry-budget")
let countCache = PanelPreviewCache(directory: countDirectory, maximumEntries: 2)
let byteDirectory = root.appendingPathComponent("byte-budget")
let byteLimit = 2 * record.count + 10
let byteCache = PanelPreviewCache(directory: byteDirectory, maximumBytes: byteLimit)
try manager.createDirectory(at: countDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
let abandoned = countDirectory.appendingPathComponent(".00000000-0000-0000-0000-000000000001.preview")
try record.write(to: abandoned)
for cache in [countCache, byteCache] {
    await cache.store(preview, for: key("a"), expiresAt: expiration, now: now)
    await cache.store(preview, for: key("b"), expiresAt: expiration, now: now.addingTimeInterval(1))
    let touched = await read(cache, "a", at: 2)
    precondition(touched == fixture)
    await cache.store(preview, for: key("c"), expiresAt: expiration, now: now.addingTimeInterval(3))
    let a = await read(cache, "a", at: 4)
    let b = await read(cache, "b", at: 4)
    let c = await read(cache, "c", at: 4)
    precondition(a == fixture && b == nil && c == fixture)
}
let countFiles = try files(countDirectory)
let byteFiles = try files(byteDirectory)
let storedBytes = try byteFiles.reduce(0) { try $0 + Data(contentsOf: $1).count }
precondition(countFiles.count == 2 && byteFiles.count == 2 && storedBytes <= byteLimit)
precondition(!manager.fileExists(atPath: abandoned.path))

// Two-pixel synthetic solid red WebP.
let webp = Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAUAAAAcQ/Y/+ByKi/wEA")!
let formats = PanelPreviewCache(directory: root.appendingPathComponent("formats"))
await formats.store(.init(data: webp, contentType: "image/webp"), for: key("webp"), expiresAt: expiration, now: now)
let webpHit = await formats.read(key("webp"), now: now)
precondition(webpHit?.data == webp && webpHit?.contentType == "image/webp")

let invalidDirectory = root.appendingPathComponent("invalid")
let invalid = PanelPreviewCache(directory: invalidDirectory)
for bad in [PanelPreviewCache.Entry(data: Data("<html>Denied</html>".utf8), contentType: "image/png"),
            .init(data: fixture, contentType: "image/jpeg"), .init(data: oversized, contentType: "image/png")] {
    await invalid.store(bad, for: key("bad"), expiresAt: expiration, now: now)
    let rejected = await read(invalid, "bad")
    precondition(rejected == nil)
}
await invalid.store(preview, for: key("good"), expiresAt: expiration, now: now)
let corrupt = try files(invalidDirectory)[0]
try Data("corrupt cache record".utf8).write(to: corrupt)
let malformed = await read(invalid, "good")
precondition(malformed == nil && !manager.fileExists(atPath: corrupt.path))
let outside = root.appendingPathComponent("outside")
try record.write(to: outside)
try manager.createSymbolicLink(at: corrupt, withDestinationURL: outside)
let alias = await read(invalid, "good")
precondition(alias == nil)
await invalid.store(preview, for: key("good"), expiresAt: expiration, now: now)
let unaffected = try Data(contentsOf: outside)
let replaced = await read(invalid, "good")
precondition(unaffected == record && replaced == fixture)

let unavailable = PanelPreviewCache(directory: outside)
await unavailable.store(preview, for: coverKey, expiresAt: expiration, now: now)
let unavailableEntry = await unavailable.read(coverKey, now: now)
precondition(unavailableEntry == nil)

let parallelDirectory = root.appendingPathComponent("parallel")
let parallel = PanelPreviewCache(directory: parallelDirectory, maximumEntries: 3)
await withTaskGroup(of: Void.self) { group in
    for index in 0..<24 {
        group.addTask {
            let item = key("concurrent/\(index)")
            await parallel.store(preview, for: item, expiresAt: expiration, now: now)
            let found = await parallel.read(item, now: now)
            precondition(found == nil || found?.data == fixture)
        }
    }
}
let parallelFiles = try files(parallelDirectory)
precondition(parallelFiles.count == 3)
print("Preview cache verified authorization and package isolation, expiry, LRU limits, corruption handling, and concurrent writes.")
SWIFT

xcrun swiftc -swift-version 6 -warnings-as-errors -target "$(uname -m)-apple-macos13.0" \
    Sources/PanelPreviewCache.swift "$work/main.swift" -o "$work/check"
"$work/check" "$work"
"$work/check" "$work" reopen
