import Foundation

// The private, one-request worker protocol uses a four-byte big-endian JSON length,
// JSON metadata, and straight RGBA8. A successful worker writes only the raw result.
enum UXPWire {
    static let maxPixels = 24_000_000
    private static let maxScriptBytes = 1_048_576
    private static let maxCommandBytes = 1_024
    private static let maxHeaderBytes = 6 * (maxScriptBytes + maxCommandBytes) + 1_024

    struct Header: Codable {
        let script: String
        let command: String
        let width: Int
        let height: Int

        func pixelByteCount() throws -> Int {
            guard width > 0, height > 0, height <= UXPWire.maxPixels / width else {
                throw WireError("Choose an RGBA image of at most \(UXPWire.maxPixels.formatted()) pixels.")
            }
            guard (1...UXPWire.maxScriptBytes).contains(script.utf8.count),
                  (1...UXPWire.maxCommandBytes).contains(command.utf8.count) else {
                throw WireError("The UXP script or command name exceeds the worker’s size limits.")
            }
            return width * height * 4
        }
    }

    static func write(_ header: Header, pixels: Data, to output: FileHandle) throws {
        guard pixels.count == (try header.pixelByteCount()) else {
            throw WireError("The UXP worker received the wrong number of source pixels.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let metadata = try encoder.encode(header)
        guard metadata.count <= maxHeaderBytes else {
            throw WireError("The UXP worker request exceeded its metadata limit.")
        }
        var length = UInt32(metadata.count).bigEndian
        try withUnsafeBytes(of: &length) { try output.write(contentsOf: Data($0)) }
        try output.write(contentsOf: metadata)
        try output.write(contentsOf: pixels)
    }

    static func read(from input: FileHandle) throws -> (header: Header, pixels: Data) {
        let prefix = try readExactly(4, from: input)
        let length = prefix.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...maxHeaderBytes).contains(length) else {
            throw WireError("The UXP worker received an invalid metadata length.")
        }
        let metadata = try readExactly(length, from: input)
        guard let header = try? JSONDecoder().decode(Header.self, from: metadata) else {
            throw WireError("The UXP worker received invalid metadata.")
        }
        let pixels = try readExactly(header.pixelByteCount(), from: input)
        guard try input.read(upToCount: 1)?.isEmpty != false else {
            throw WireError("The UXP worker received extra data after the source pixels.")
        }
        return (header, pixels)
    }

    private static func readExactly(_ count: Int, from input: FileHandle) throws -> Data {
        guard let data = try input.read(upToCount: count), data.count == count else {
            throw WireError("The UXP worker received an incomplete request.")
        }
        return data
    }

    private struct WireError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
