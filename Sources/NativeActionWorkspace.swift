import Darwin
import Foundation

/// A PhotoCraft engine running in a private process. Only this worker's scoped
/// exchange directory is visible to its document and pixel operations.
final class NativeActionWorkspace: @unchecked Sendable {
    static let maxPixels = 16_777_216
    static let maxLayeredBytes = 384 * 1_024 * 1_024
    private static let maxRequestBytes = 65_536
    private static let maxMessageBytes = 2 * 1_024 * 1_024
    private static let maxSteps = 512
    private static let timeout: UInt64 = 45_000_000_000
    /// Requests whose failure the worker may report as recoverable (it changed no document).
    private static let recoverableCommands: Set<String> = ["step", "checkpoint", "restoreCheckpoint", "releaseCheckpoint"]

    /// The worker's `value` and `state`, parsed once by Foundation. They are immutable
    /// property-list objects that WebKit accepts as a panel reply without another encoding pass.
    struct ResultBody: @unchecked Sendable {
        let value: Any?
        let state: Any?
    }

    struct Answer: Sendable {
        let result: ResultBody?
        var pixels: Data?
        var renderedFile: URL?
        var editableResult: EditableResult?
        var releasedResult: ReleasedResult?
    }

    /// A failed request that left the worker's documents unchanged (a read): the worker keeps
    /// serving and the operation may continue.
    struct RecoverableFailure: LocalizedError {
        let errorDescription: String?
    }

    struct Source: Sendable {
        let file: URL
        var layerIndex: Int? = nil
    }

    struct EditableResult: Sendable {
        let source: Source
        let layer: EditableLayer
    }

    struct ReleasedResult: Sendable {
        let file: URL
        let layerIndices: [Int]
    }

    struct EditableLayer: Encodable, Sendable {
        let name: String
        let generatorSettings: JSONValue?

        init(state: Any?) throws {
            guard let document = state as? [String: Any],
                  case .integer(let active)? = document["activeLayer"].flatMap({ try? JSONValue(shallow: $0) }),
                  let layers = document["layers"] as? [Any] else {
                throw WorkspaceFailure("The Photoshop worker did not identify the active Smart Object.")
            }
            for case let layer as [String: Any] in layers {
                guard case .integer(active)? = layer["id"].flatMap({ try? JSONValue(shallow: $0) }),
                      layer["kind"] as? String == "Smart Object",
                      let name = layer["name"] as? String else { continue }
                self.name = name
                if let properties = layer["actionProperties"] as? [String: Any] {
                    generatorSettings = try properties["generatorSettings"].map { try JSONValue(foundation: $0) }
                } else {
                    generatorSettings = nil
                }
                return
            }
            throw WorkspaceFailure("The Photoshop worker did not identify the active Smart Object.")
        }
    }

    struct Asset: Sendable {
        let path: String
        let data: Data
        let immutable: Bool

        init(path: String, data: Data, immutable: Bool = true) {
            self.path = path
            self.data = data
            self.immutable = immutable
        }
    }

    private let executable: URL
    private let source: Source
    private let directory: URL
    private let process = Process()
    private var socket: FileHandle?
    private var pending = Data()
    private var stagedAssets: [String: String] = [:]
    private var stagedAssetCount = 0
    private var stagedBytes = 0
    private var nextID: UInt64 = 0

    convenience init(executable: URL, input: URL) throws {
        try self.init(executable: executable, source: Source(file: input))
    }

    init(executable: URL, source: Source) throws {
        self.executable = executable
        self.source = source
        let base = source.file.deletingLastPathComponent()
        directory = base.appendingPathComponent("actions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
    }

    deinit {
        stop()
        try? FileManager.default.removeItem(at: directory)
    }

    /// PanelWindow serializes requests and retains the worker until the current
    /// call completes, including if its WebKit panel closes during a step.
    func perform(_ fields: [String: JSONValue], command: String, asset: Asset? = nil,
                 upload: Data? = nil) throws -> Answer {
        do {
            if command == "begin" { try start() }
            guard let socket else { throw WorkspaceFailure("The Photoshop action workspace has closed.") }
            if let upload {
                try upload.write(to: directory.appendingPathComponent("write.rgba"), options: .atomic)
            }
            defer {
                if upload != nil { try? FileManager.default.removeItem(at: directory.appendingPathComponent("write.rgba")) }
            }
            var request = fields
            if command == "begin", let layerIndex = source.layerIndex {
                request["sourceLayerIndex"] = .integer(Int64(layerIndex))
            }
            if let asset { request["file"] = .string(try stage(asset)) }
            if upload != nil { request["file"] = .string("write.rgba") }
            nextID += 1
            guard nextID <= Self.maxSteps else { throw WorkspaceFailure("The panel exceeded the Photoshop action limit.") }
            request["command"] = .string(command)
            request["id"] = .integer(Int64(nextID))
            let encoded = try JSONEncoder().encode(request)
            guard encoded.count < Self.maxRequestBytes else { throw WorkspaceFailure("The Photoshop action request is too large.") }
            let deadline = DispatchTime.now().uptimeNanoseconds + Self.timeout
            try send(encoded + Data([10]), descriptor: socket.fileDescriptor, deadline: deadline)
            let reply = try Self.reply(readLine(descriptor: socket.fileDescriptor, deadline: deadline))
            guard case .integer(let id)? = reply.id, id >= 0, UInt64(id) == nextID, case .boolean(let ok)? = reply.ok else {
                throw WorkspaceFailure("The Photoshop action worker returned an invalid reply.")
            }
            guard ok else {
                let reason = reply.error ?? "The Photoshop action could not run."
                // A failed read or history checkpoint request left the worker's documents as they were.
                if reply.recoverable, Self.recoverableCommands.contains(command) {
                    throw RecoverableFailure(errorDescription: reason)
                }
                throw WorkspaceFailure(reason)
            }
            if command == "finish" {
                guard case .object(let value)? = try reply.result?.value.map({ try JSONValue(foundation: $0) }) else {
                    throw WorkspaceFailure("The Photoshop action worker returned no result.")
                }
                var answer = Answer(result: reply.result)
                if let size = value["bytes"] {
                    let maxPNGBytes = 128 * 1_024 * 1_024
                    guard case .integer(let length) = size, (1...Int64(maxPNGBytes)).contains(length) else {
                        throw WorkspaceFailure("The Photoshop worker returned an invalid raster result.")
                    }
                    let file = directory.appendingPathComponent("result.png")
                    try Self.checkFile(file, maxBytes: maxPNGBytes, exactBytes: Int(length))
                    answer.renderedFile = file
                }
                if case .boolean(true) = fields["renderOnly"] {
                    // Keep a private native source only when requested. The rendered result is
                    // still mandatory, and a PSD/released-layer transfer is never accepted here.
                    let retainsSource = fields["retainEditableSource"] == .boolean(true)
                    guard answer.renderedFile != nil, value["psdBytes"] == nil, value["releasedLayerIndices"] == nil,
                          (value["resultLayerIndex"] == nil) == (value["nativeBytes"] == nil),
                          retainsSource || ["resultLayerIndex", "nativeBytes"].allSatisfy({ value[$0] == nil }) else {
                        throw WorkspaceFailure("The Photoshop worker returned an unexpected layered result.")
                    }
                }
                if value["resultLayerIndex"] != nil || value["releasedLayerIndices"] != nil {
                    let layeredFile: URL
                    let size: JSONValue?
                    if let nativeBytes = value["nativeBytes"] {
                        let nativeRequested = fields["preferLayeredResult"] == .boolean(true) ||
                            fields["renderOnly"] == .boolean(true) && fields["retainEditableSource"] == .boolean(true)
                        guard nativeRequested, value["psdBytes"] == nil else {
                            throw WorkspaceFailure("The Photoshop worker returned an unexpected native document.")
                        }
                        layeredFile = directory.appendingPathComponent("result.pcraft")
                        size = nativeBytes
                    } else {
                        layeredFile = directory.appendingPathComponent("result.psd")
                        size = value["psdBytes"]
                    }
                    guard case .integer(let length) = size, (1...Int64(Self.maxLayeredBytes)).contains(length) else {
                        throw WorkspaceFailure("The Photoshop worker returned an invalid layered result.")
                    }
                    try Self.checkFile(layeredFile, maxBytes: Int(length), exactBytes: Int(length))
                    if case .integer(let index) = value["resultLayerIndex"],
                       (0..<32_768).contains(index), value["releasedLayerIndices"] == nil {
                        answer.editableResult = EditableResult(source: Source(file: layeredFile, layerIndex: Int(index)),
                                                              layer: try EditableLayer(state: reply.result?.state))
                    } else if case .array(let raw) = value["releasedLayerIndices"],
                              (1...64).contains(raw.count), value["resultLayerIndex"] == nil {
                        let indices = raw.compactMap { item -> Int? in
                            guard case .integer(let index) = item, (0..<32_768).contains(index) else { return nil }
                            return Int(index)
                        }
                        guard indices.count == raw.count,
                              zip(indices, indices.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else {
                            throw WorkspaceFailure("The Photoshop worker returned invalid released layer indices.")
                        }
                        answer.releasedResult = ReleasedResult(file: layeredFile, layerIndices: indices)
                    } else {
                        throw WorkspaceFailure("The Photoshop worker returned an invalid layered result.")
                    }
                }
                if answer.renderedFile == nil {
                    guard case .boolean(true) = fields["preferLayeredResult"],
                          answer.editableResult != nil || answer.releasedResult != nil else {
                        throw WorkspaceFailure("The Photoshop action worker returned no image.")
                    }
                }
                stop()
                return answer
            }
            if command == "readPixels" {
                guard case .object(let details)? = try reply.result?.value.map({ try JSONValue(foundation: $0) }),
                      case .integer(let width) = details["width"], width > 0, width <= Int64(Self.maxPixels),
                      case .integer(let height) = details["height"], height > 0, height <= Int64(Self.maxPixels) / width,
                      case .integer(let components) = details["components"], components == 3 || components == 4 else {
                    throw WorkspaceFailure("The Photoshop action worker returned invalid pixel dimensions.")
                }
                let location = directory.appendingPathComponent("read.rgba")
                defer { try? FileManager.default.removeItem(at: location) }
                let expected = Int(width * height * components)
                let properties = try location.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard properties.isRegularFile == true, properties.isSymbolicLink == false,
                      properties.fileSize == expected else { throw WorkspaceFailure("The worker's Photoshop pixel data is incomplete.") }
                let bytes = try Data(contentsOf: location)
                guard bytes.count == expected else { throw WorkspaceFailure("The worker's Photoshop pixel data changed.") }
                return Answer(result: reply.result, pixels: bytes)
            }
            return Answer(result: reply.result)
        } catch let error as RecoverableFailure {
            throw error
        } catch {
            stop()
            throw error
        }
    }

    private struct Reply {
        let id: JSONValue?
        let ok: JSONValue?
        let result: ResultBody?
        let error: String?
        let recoverable: Bool
    }

    /// Replies carry the panel's whole layer tree after every step. Foundation parses it far
    /// faster than `Codable`, and the panel receives the parsed objects unchanged.
    private static func reply(_ line: Data) throws -> Reply {
        guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw WorkspaceFailure("The Photoshop action worker returned an invalid reply.")
        }
        // As with the former Decodable reply, a JSON null is an absent field.
        func field(_ object: [String: Any], _ key: String) -> Any? {
            object[key].flatMap { $0 is NSNull ? nil : $0 }
        }
        var result: ResultBody?
        if let body = field(frame, "result") {
            guard let body = body as? [String: Any] else {
                throw WorkspaceFailure("The Photoshop action worker returned an invalid reply.")
            }
            result = ResultBody(value: field(body, "value"), state: field(body, "state"))
        }
        let error = field(frame, "error")
        guard error == nil || error is String else {
            throw WorkspaceFailure("The Photoshop action worker returned an invalid reply.")
        }
        return Reply(id: try field(frame, "id").map { try JSONValue(shallow: $0) },
                     ok: try field(frame, "ok").map { try JSONValue(shallow: $0) },
                     result: result, error: error as? String,
                     recoverable: (field(frame, "recoverable") as? NSNumber).map {
                         CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue
                     } ?? false)
    }

    private func stage(_ asset: Asset) throws -> String {
        if asset.immutable, let name = stagedAssets[asset.path] { return name }
        let ext = (asset.path as NSString).pathExtension.lowercased()
        guard ["psd", "png", "jpg", "jpeg"].contains(ext) else {
            throw WorkspaceFailure("Photoshop placement supports PSD, PNG, and JPEG files.")
        }
        guard asset.data.count <= 64 * 1_024 * 1_024 else {
            throw WorkspaceFailure("This asset is \(asset.data.count) bytes. Photoshop placement supports up to 64 MiB per file.")
        }
        guard asset.data.count <= 256 * 1_024 * 1_024 - stagedBytes,
              stagedAssetCount < 256 else {
            throw WorkspaceFailure("The panel exceeded the Photoshop template storage limit.")
        }
        let name = "asset-\(UUID().uuidString).\(ext)"
        try asset.data.write(to: directory.appendingPathComponent(name), options: .withoutOverwriting)
        if asset.immutable { stagedAssets[asset.path] = name }
        stagedAssetCount += 1
        stagedBytes += asset.data.count
        return name
    }

    private func start() throws {
        guard socket == nil, nextID == 0, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw WorkspaceFailure("The PhotoCraft Photoshop worker is unavailable.")
        }
        let native = source.layerIndex != nil
        let ext = source.file.pathExtension.lowercased()
        guard native ? (ext == "pcraft" || ext == "psd") : ext == "png" else {
            throw WorkspaceFailure("The Photoshop workspace received an unsupported source document.")
        }
        try Self.checkFile(source.file, maxBytes: native ? Self.maxLayeredBytes : 64 * 1_024 * 1_024)
        let input = directory.appendingPathComponent("source.\(ext)")
        try FileManager.default.copyItem(at: source.file, to: input)
        var descriptors = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw WorkspaceFailure("The PhotoCraft Photoshop worker connection could not be created.")
        }
        let local = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let mode = fcntl(local.fileDescriptor, F_GETFL)
        guard mode >= 0, fcntl(local.fileDescriptor, F_SETFL, mode | O_NONBLOCK) == 0,
              fcntl(local.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(child.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(local.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw WorkspaceFailure("The PhotoCraft Photoshop worker connection could not be configured.")
        }
        process.executableURL = executable
        process.arguments = ["--plugincraft-workspace", directory.path]
        // This subprocess does not need the editor's control endpoint, token or settings.
        process.environment = [:]
        process.standardInput = child
        process.standardOutput = child
        process.standardError = FileHandle.nullDevice
        try process.run()
        try child.close()
        socket = local
    }

    private static func checkFile(_ file: URL, maxBytes: Int, exactBytes: Int? = nil) throws {
        let properties = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink == false,
              let length = properties.fileSize, (1...maxBytes).contains(length),
              exactBytes == nil || exactBytes == length else {
            throw WorkspaceFailure("The Photoshop workspace received an invalid image file.")
        }
    }

    private func stop() {
        try? socket?.close()
        socket = nil
        if process.isRunning { process.terminate() }
    }

    private func wait(_ descriptor: Int32, for events: Int16, deadline: UInt64) throws {
        var item = pollfd(fd: descriptor, events: events, revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw WorkspaceFailure("The PhotoCraft Photoshop worker timed out.") }
            let milliseconds = Int32((deadline - now + 999_999) / 1_000_000)
            let count = poll(&item, 1, milliseconds)
            if count > 0 { return }
            if count < 0 && errno == EINTR { continue }
            if count == 0 { throw WorkspaceFailure("The PhotoCraft Photoshop worker timed out.") }
            throw WorkspaceFailure("The PhotoCraft Photoshop worker connection failed.")
        }
    }

    private func send(_ data: Data, descriptor: Int32, deadline: UInt64) throws {
        var sent = 0
        while sent < data.count {
            try wait(descriptor, for: Int16(POLLOUT), deadline: deadline)
            let count = data.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress?.advanced(by: sent), bytes.count - sent)
            }
            if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard count > 0 else { throw WorkspaceFailure("The PhotoCraft Photoshop worker stopped reading requests.") }
            sent += count
        }
    }

    private func readLine(descriptor: Int32, deadline: UInt64) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            if let end = pending.firstIndex(of: 10) {
                let frame = Data(pending[..<end])
                pending.removeSubrange(...end)
                return frame
            }
            guard pending.count <= Self.maxMessageBytes - bytes.count else {
                throw WorkspaceFailure("The Photoshop action reply is too large.")
            }
            try wait(descriptor, for: Int16(POLLIN), deadline: deadline)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && [EAGAIN, EINTR].contains(errno) { continue }
            guard count > 0 else { throw WorkspaceFailure("The PhotoCraft Photoshop worker exited during an action.") }
            pending.append(contentsOf: bytes[..<count])
        }
    }
}

private struct WorkspaceFailure: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

extension JSONValue {
    /// Converts JSONSerialization output with the same typing as `JSONValue`'s decoder:
    /// an integral number in `Int64` range is an integer, and booleans stay booleans.
    init(foundation object: Any, depth: Int = 0) throws {
        guard depth <= 256 else { throw WorkspaceFailure("The Photoshop worker reply is nested too deeply.") }
        if let array = object as? [Any] {
            self = .array(try array.map { try JSONValue(foundation: $0, depth: depth + 1) })
        } else if let dictionary = object as? [String: Any] {
            self = .object(try dictionary.mapValues { try JSONValue(foundation: $0, depth: depth + 1) })
        } else {
            self = try JSONValue(shallow: object)
        }
    }

    /// A scalar from JSONSerialization. Arrays and objects are rejected.
    init(shallow object: Any) throws {
        if object is NSNull {
            self = .null
        } else if let number = object as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .boolean(number.boolValue)
            } else if !CFNumberIsFloatType(number), let integer = number as? Int64 {
                self = .integer(integer)
            } else if let integer = Int64(exactly: number.doubleValue) {
                self = .integer(integer)
            } else {
                self = .number(number.doubleValue)
            }
        } else if let string = object as? String {
            self = .string(string)
        } else {
            throw WorkspaceFailure("The Photoshop worker returned an invalid value.")
        }
    }
}
