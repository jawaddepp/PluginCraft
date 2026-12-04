import CryptoKit
import Darwin
import Foundation
import zlib

/// A report of what a CCX declares. Inspection never loads its plugin code.
struct CCXPackage: Encodable {
    struct Host: Encodable {
        let app: String
        let minVersion: String
        let maxVersion: String?
        let apiVersion: Int?
    }

    struct Entrypoint: Encodable, Sendable {
        let id: String
        let type: String
        let label: String
        let minimumWidth: Double?
    }

    let id: String
    let name: String
    let version: String
    let manifestVersion: Int
    let main: String
    let hosts: [Host]
    let entrypoints: [Entrypoint]
    let requiredPermissions: [String: JSONValue]
    let targetsPhotoshop: Bool
    let isHybrid: Bool

    static func inspect(_ archive: URL) throws -> CCXPackage {
        try inspect(CCXFile(archive))
    }

    struct Panel: Sendable {
        let id: String
        let name: String
        let version: String
        let main: String
        let manifestVersion: Int
        let entrypoints: [Entrypoint]
        let assets: [String: Data]
        fileprivate let templates: TemplateAssets
        var assetPaths: [String] { (Array(assets.keys) + templates.entries.keys).sorted() }

        @MainActor
        func asset(_ path: String) throws -> Data? {
            if let data = assets[path] { return data }
            return try templates.read(path)
        }

        let fingerprint: String
        let permissions: [String: JSONValue]
    }

    static func loadPanel(_ archive: URL) throws -> Panel {
        let file = try CCXFile(archive)
        let package = try inspect(file)
        let panels = package.entrypoints.filter { $0.type == "panel" }
        guard package.targetsPhotoshop, !package.isHybrid, !panels.isEmpty,
              ["html", "htm"].contains((package.main as NSString).pathExtension.lowercased()) else {
            throw CCXError("Choose a Photoshop CCX with an HTML panel and no native add-ons.")
        }
        let extensions: Set<String> = ["html", "htm", "css", "js", "mjs", "json", "png", "jpg", "jpeg", "gif", "svg", "webp", "ico", "woff", "woff2", "ttf", "txt", "q8", "wasm", "mp4", "webm", "bin"]
        let memberLimit = 32 * 1_024 * 1_024
        let totalLimit = 80 * 1_024 * 1_024
        var templateBudget = 256 * 1_024 * 1_024
        var packedBudget = 160 * 1_024 * 1_024
        var templates: [String: CCXFile.Payload] = [:]
        var total = 0
        var hash = SHA256()
        var assets: [String: Data] = [:]
        for name in file.members.keys.sorted() {
            guard let member = file.members[name], !member.isDirectory else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "psd" || ext == "raw" {
                guard member.size <= templateBudget, member.packedSize <= packedBudget else {
                    throw CCXError("The CCX panel exceeds the template asset limit.")
                }
                let payload = try file.payload(name, label: "panel template", maxSize: memberLimit, allowEmpty: true)
                // Storage is scoped to every visible asset. Hash the packed snapshot
                // so a panel can open without inflating all its template images.
                hash.update(data: Data("template:\(name.utf8.count):\(name):\(member.method):\(member.size):\(member.packedSize):".utf8))
                hash.update(data: payload.packed)
                templates[name] = payload
                templateBudget -= member.size
                packedBudget -= member.packedSize
                continue
            }
            guard extensions.contains(ext) else { continue }
            guard member.size <= totalLimit - total else { throw CCXError("The CCX panel exceeds the asset limit.") }
            let data = try file.contents(name, label: "panel asset", maxSize: memberLimit, allowEmpty: true)
            total += data.count
            hash.update(data: Data("\(name.utf8.count):\(name):\(data.count):".utf8))
            hash.update(data: data)
            assets[name] = data
        }
        guard assets[package.main]?.isEmpty == false else { throw CCXError("The CCX panel’s HTML is missing.") }
        let key = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return Panel(id: package.id, name: package.name, version: package.version, main: package.main, manifestVersion: package.manifestVersion,
                     entrypoints: panels,
                     assets: assets, templates: TemplateAssets(templates), fingerprint: key, permissions: package.requiredPermissions)
    }

    static func loadCommand(_ archive: URL, id: String?) throws -> (package: CCXPackage, command: Entrypoint, script: String) {
        let file = try CCXFile(archive)
        let package = try inspect(file)
        guard package.targetsPhotoshop else {
            throw CCXError("Choose a CCX that targets Adobe Photoshop.")
        }
        guard !package.isHybrid else {
            throw CCXError("This CCX requires native UXP add-ons.")
        }
        let commands = package.entrypoints.filter { $0.type == "command" }
        guard !commands.isEmpty else {
            throw CCXError("This CCX has no UXP command entrypoint. UXP panels require a panel host.")
        }
        let command: Entrypoint
        if let id {
            guard let matching = commands.first(where: { $0.id == id }) else {
                throw CCXError("The requested entrypoint is not a command in this CCX.")
            }
            command = matching
        } else {
            guard commands.count == 1, let onlyCommand = commands.first else {
                throw CCXError("Choose a command ID for this CCX. It contains more than one command.")
            }
            command = onlyCommand
        }
        guard package.main.lowercased().hasSuffix(".js") else {
            throw CCXError("PluginCraft runs UXP commands with a JavaScript (.js) main file.")
        }
        let data = try file.contents(package.main, label: "main script")
        guard let script = String(data: data, encoding: .utf8) else {
            throw CCXError("The CCX main script must use UTF-8 encoding.")
        }
        return (package, command, script)
    }

    private static func inspect(_ file: CCXFile) throws -> CCXPackage {
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: file.manifest())
        } catch is DecodingError {
            throw CCXError("manifest.json is not a valid UXP manifest.")
        }
        guard let manifestVersion = manifest.manifestVersion.value, (4...6).contains(manifestVersion) else {
            throw CCXError("PluginCraft can inspect UXP manifest versions 4, 5, and 6.")
        }

        let declaredMain = manifest.main ?? "main.js"
        let main = declaredMain.hasPrefix("./") ? String(declaredMain.dropFirst(2)) : declaredMain
        guard file.members[main]?.isDirectory == false else {
            throw CCXError("The CCX does not contain the main file declared in its manifest.")
        }
        let hosts = try manifest.host.values.map { value in
            Host(app: try checkedText(value.app), minVersion: try checkedText(value.minVersion),
                 maxVersion: try value.maxVersion.map(checkedText), apiVersion: value.data?.apiVersion)
        }
        let entrypoints = try manifest.entrypoints.map { value in
            Entrypoint(id: try checkedText(value.id), type: try checkedText(value.type),
                       label: try checkedText(manifest.localized(value.label.value)),
                       minimumWidth: value.minimumWidth)
        }
        guard !hosts.isEmpty, Set(entrypoints.map(\.id)).count == entrypoints.count else {
            throw CCXError("The UXP manifest needs a host and unique entrypoint IDs.")
        }

        let permissions = manifest.requiredPermissions ?? [:]
        let hasAddonPermission = if case .boolean(true) = permissions["enableAddon"] { true } else { false }
        let hasAddonMember = file.members.keys.contains { $0.lowercased().hasSuffix(".uxpaddon") }
        return CCXPackage(
            id: try checkedText(manifest.id), name: try checkedText(manifest.localized(manifest.name.value)),
            version: try checkedText(manifest.version), manifestVersion: manifestVersion, main: main,
            hosts: hosts, entrypoints: entrypoints, requiredPermissions: permissions,
            targetsPhotoshop: hosts.contains { $0.app.caseInsensitiveCompare("PS") == .orderedSame },
            isHybrid: (manifest.addon?.isEmpty == false) || hasAddonPermission || hasAddonMember
        )
    }

    private static func checkedText(_ value: String) throws -> String {
        guard value.utf8.count <= 1_024, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CCXError("The UXP manifest contains an invalid text field.")
        }
        return value
    }
}

enum JSONValue: Codable, Equatable, Sendable {
    case null
    case boolean(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let boolean = try? value.decode(Bool.self) { self = .boolean(boolean) }
        else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .boolean(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

private struct CCXError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

private struct Manifest: Decodable {
    struct Version: Decodable {
        let value: Int?
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let number = try? container.decode(Int.self) { value = number }
            else { value = Int(try container.decode(String.self)) }
        }
    }

    struct LocalizedText: Decodable {
        let value: String
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) { value = text }
            else {
                guard let text = try container.decode([String: String].self)["default"] else {
                    throw CCXError("A localized UXP manifest field needs a default value.")
                }
                value = text
            }
        }
    }

    struct Host: Decodable {
        struct HostData: Decodable { let apiVersion: Int? }
        let app: String
        let minVersion: String
        let maxVersion: String?
        let data: HostData?
    }

    struct HostList: Decodable {
        let values: [Host]
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let host = try? container.decode(Host.self) { values = [host] }
            else { values = try container.decode([Host].self) }
        }
    }

    struct Entrypoint: Decodable {
        let id: String
        let type: String
        let label: LocalizedText
        let minimumSize: JSONValue?

        var minimumWidth: Double? {
            guard case .object(let size) = minimumSize else { return nil }
            let width: Double
            switch size["width"] {
            case .integer(let value): width = Double(value)
            case .number(let value): width = value
            default: return nil
            }
            return (1...1200).contains(width) ? width : nil
        }
    }

    let manifestVersion: Version
    let id: String
    let name: LocalizedText
    let version: String
    let main: String?
    let host: HostList
    let entrypoints: [Entrypoint]
    let requiredPermissions: [String: JSONValue]?
    let strings: JSONValue?
    let addon: [String: JSONValue]?

    func localized(_ value: String) -> String {
        guard case .object(let translations) = strings else { return value }
        switch translations[value] {
        case .string(let text): return text
        case .object(let languages):
            if case .string(let text) = languages["default"] { return text }
        default: break
        }
        return value
    }
}

// Retain immutable ZIP payloads so editing or removing the source archive cannot
// change an open panel. Chunked JS reads reuse one decoded template per panel.
private final class TemplateAssets: Sendable {
    let entries: [String: CCXFile.Payload]
    @MainActor private var cached: (path: String, bytes: Data)?

    init(_ entries: [String: CCXFile.Payload]) { self.entries = entries }

    @MainActor
    func read(_ path: String) throws -> Data? {
        if let cached, cached.path == path { return cached.bytes }
        guard let payload = entries[path] else { return nil }
        let bytes = try payload.decode(label: "panel template")
        cached = (path, bytes)
        return bytes
    }
}

/// Reads ZIP directory metadata and inflates only explicitly requested, bounded members.
private struct CCXFile {
    struct Member {
        let isDirectory: Bool
        let flags: Int
        let method: Int
        let checksum: Int
        let packedSize: Int
        let size: Int
        let offset: Int
    }

    private let file: FileHandle
    private let directoryOffset: Int
    let members: [String: Member]

    init(_ archive: URL) throws {
        guard archive.isFileURL, archive.pathExtension.lowercased() == "ccx" else {
            throw CCXError("Choose an Adobe UXP package with a .ccx extension.")
        }
        // Open nonblocking and validate the opened descriptor so a FIFO cannot stall inspection.
        let fd = Darwin.open(archive.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CCXError("The CCX could not be opened.") }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 22, info.st_size <= Int64(UInt32.max) else {
            throw CCXError("The CCX must be a regular ZIP file smaller than 4 GB.")
        }

        let length = Int(info.st_size)
        let tailOffset = max(0, length - 65_557)
        let tail = try Self.read(file, offset: tailOffset, count: length - tailOffset)
        let endRecord = stride(from: tail.count - 22, through: 0, by: -1).first { index in
            tail.u32(index) == 0x06054b50 && index + 22 + tail.u16(index + 20) == tail.count
        }
        guard let endRecord, tail.u16(endRecord + 4) == 0, tail.u16(endRecord + 6) == 0 else {
            throw CCXError("The CCX has no supported ZIP directory.")
        }
        let entryCount = tail.u16(endRecord + 10)
        let directorySize = tail.u32(endRecord + 12)
        directoryOffset = tail.u32(endRecord + 16)
        guard entryCount == tail.u16(endRecord + 8), (1...10_000).contains(entryCount),
              (46...16 * 1_024 * 1_024).contains(directorySize),
              directoryOffset + directorySize == tailOffset + endRecord else {
            throw CCXError("The CCX ZIP directory is invalid or exceeds the inspection limits.")
        }
        let directory = try Self.read(file, offset: directoryOffset, count: directorySize)
        members = try Self.parseDirectory(directory, entryCount: entryCount, localEnd: directoryOffset)
    }

    private static func parseDirectory(_ data: Data, entryCount: Int, localEnd: Int) throws -> [String: Member] {
        var position = 0
        var result: [String: Member] = [:]
        var paths: Set<String> = []
        for _ in 0..<entryCount {
            guard position <= data.count - 46, data.u32(position) == 0x02014b50 else {
                throw CCXError("The CCX contains an invalid ZIP entry.")
            }
            let nameLength = data.u16(position + 28)
            let nameStart = position + 46
            let nameEnd = nameStart + nameLength
            let next = nameEnd + data.u16(position + 30) + data.u16(position + 32)
            guard (1...4_096).contains(nameLength), next <= data.count,
                  let name = String(data: data[nameStart..<nameEnd], encoding: .utf8) else {
                throw CCXError("A CCX entry has an invalid UTF-8 name.")
            }
            let isDirectory = name.hasSuffix("/")
            let path = isDirectory ? String(name.dropLast()) : name
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.contains("\\"), !path.contains(":"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw CCXError("The CCX contains an unsafe or duplicate ZIP path.")
            }
            let offset = data.u32(position + 42)
            let packedSize = data.u32(position + 20)
            let size = data.u32(position + 24)
            let platform = data[position + 5]
            let unixType = (data.u32(position + 38) >> 16) & 0xf000
            guard data.u16(position + 34) == 0, offset + 30 + packedSize <= localEnd,
                  size < Int(UInt32.max), platform != 3 || [0, 0x4000, 0x8000].contains(unixType),
                  platform != 3 || unixType == 0 || isDirectory == (unixType == 0x4000) else {
                throw CCXError("The CCX contains an unsupported ZIP entry.")
            }
            result[path] = Member(isDirectory: isDirectory, flags: data.u16(position + 8),
                                  method: data.u16(position + 10), checksum: data.u32(position + 16),
                                  packedSize: packedSize, size: size, offset: offset)
            position = next
        }
        if position != data.count {
            // A ZIP may carry a digital signature record after the directory headers.
            guard position <= data.count - 6, data.u32(position) == 0x05054b50,
                  position + 6 + data.u16(position + 4) == data.count else {
                throw CCXError("The CCX ZIP directory has unexpected data.")
            }
        }
        return result
    }

    func manifest() throws -> Data {
        guard members["manifest.json"]?.isDirectory == false else {
            throw CCXError("The CCX does not contain a root manifest.json.")
        }
        return try contents("manifest.json", label: "manifest")
    }

    func contents(_ name: String, label: String, maxSize: Int = 1_048_576, allowEmpty: Bool = false) throws -> Data {
        try payload(name, label: label, maxSize: maxSize, allowEmpty: allowEmpty).decode(label: label)
    }

    struct Payload: Sendable {
        let packed: Data
        let member: Member

        func decode(label: String) throws -> Data {
            let data = try member.method == 0 ? packed : CCXFile.inflate(packed, size: member.size, label: label)
            let checksum = data.withUnsafeBytes { raw in
                crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, UInt32(raw.count))
            }
            guard data.count == member.size, Int(checksum) == member.checksum else {
                throw CCXError("The CCX \(label) is damaged.")
            }
            return data
        }
    }

    func payload(_ name: String, label: String, maxSize: Int, allowEmpty: Bool) throws -> Payload {
        guard let member = members[name], !member.isDirectory else {
            throw CCXError("The CCX does not contain its \(label).")
        }
        let minimum = allowEmpty ? 0 : 1
        guard (minimum...maxSize).contains(member.size), (minimum...(maxSize + 1_048_576)).contains(member.packedSize),
              [0, 8].contains(member.method), member.flags & 0x2041 == 0 else {
            throw CCXError("The CCX \(label) is oversized or uses unsupported ZIP encoding.")
        }
        let header = try Self.read(file, offset: member.offset, count: 30)
        let nameLength = header.u16(26)
        let payload = member.offset + 30 + nameLength + header.u16(28)
        guard header.u32(0) == 0x04034b50, header.u16(6) == member.flags,
              header.u16(8) == member.method, nameLength == name.utf8.count,
              payload + member.packedSize <= directoryOffset,
              try Self.read(file, offset: member.offset + 30, count: nameLength) == Data(name.utf8) else {
            throw CCXError("The CCX \(label) ZIP headers disagree.")
        }
        let packed = try Self.read(file, offset: payload, count: member.packedSize)
        return Payload(packed: packed, member: member)
    }

    private static func read(_ file: FileHandle, offset: Int, count: Int) throws -> Data {
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else {
            throw CCXError("The CCX ended unexpectedly while reading ZIP metadata.")
        }
        return data
    }

    private static func inflate(_ packed: Data, size: Int, label: String) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw CCXError("The CCX \(label) decompressor could not start.")
        }
        defer { inflateEnd(&stream) }
        var expanded = Data(count: size + 1)
        let status = packed.withUnsafeBytes { input in
            expanded.withUnsafeMutableBytes { output in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(input.count)
                stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = UInt32(output.count)
                return zlib.inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_in == packed.count, stream.total_out == size else {
            throw CCXError("The CCX \(label) has an invalid compressed length.")
        }
        expanded.removeLast()
        return expanded
    }
}

private extension Data {
    // All offsets come from validated ZIP record ranges.
    func u16(_ offset: Int) -> Int {
        Int(self[offset]) | (Int(self[offset + 1]) << 8)
    }

    func u32(_ offset: Int) -> Int {
        u16(offset) | (u16(offset + 2) << 16)
    }
}
