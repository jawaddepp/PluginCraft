import Darwin
import Foundation

struct UXPHost {
    private static let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    private static let timeout: DispatchTimeInterval = .seconds(12)
    private static let maxResponse = 22 * 1_024 * 1_024

    let worker: URL

    init(worker: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PluginCraftUXPWorker")) {
        self.worker = worker
    }

    func apply(script: String, command: String, input: URL, output: URL) throws -> Bool {
        let image = try UXPPixels(input: input)
        let rgba = try execute(Request(script: script, command: command, width: image.width,
                                       height: image.height, rgba: image.rgba))
        try image.save(rgba: rgba, output: output)
        return true
    }

    private struct Request: Encodable {
        let script: String
        let command: String
        let width: Int
        let height: Int
        let rgba: Data
    }

    private struct Response: Decodable { let rgba: Data }

    private func execute(_ request: Request) throws -> Data {
        let files = FileManager.default
        let worker = worker.resolvingSymlinksInPath()
        guard files.isExecutableFile(atPath: worker.path) else {
            throw UXPHostError("The UXP worker is missing. Rebuild PluginCraft with build.sh.")
        }
        guard files.isExecutableFile(atPath: Self.sandbox.path) else {
            throw UXPHostError("This version requires macOS’s sandbox-exec to run CCX commands.")
        }

        // Private files keep both directions bounded without a pipe that can block the worker.
        // The child inherits only these open descriptors. The sandbox has no rule for their paths.
        let folder = files.temporaryDirectory.appendingPathComponent("PluginCraft-UXP-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(request)
        guard data.count <= 32 * 1_024 * 1_024 else {
            throw UXPHostError("The command input is too large for the UXP worker.")
        }
        let input = folder.appendingPathComponent("request.json")
        let output = folder.appendingPathComponent("response.json")
        let log = folder.appendingPathComponent("worker.log")
        try data.write(to: input, options: .withoutOverwriting)
        try Data().write(to: output, options: .withoutOverwriting)
        try Data().write(to: log, options: .withoutOverwriting)
        let inputHandle = try FileHandle(forReadingFrom: input)
        let outputHandle = try FileHandle(forWritingTo: output)
        let errorHandle = try FileHandle(forWritingTo: log)
        defer { try? inputHandle.close(); try? outputHandle.close(); try? errorHandle.close() }

        let process = Process()
        process.executableURL = Self.sandbox
        process.arguments = ["-D", "worker=\(worker.path)", "-p", Self.profile, worker.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "JSC_useJIT": "false"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = inputHandle
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + Self.timeout) == .timedOut {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw UXPHostError("The UXP command exceeded the 12-second time limit.")
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let message = try Self.read(log, limit: 512)
            let detail = String(decoding: message.prefix(512), as: UTF8.self)
                .split(whereSeparator: \.isNewline).first.map(String.init)
            throw UXPHostError(detail ?? "The sandboxed UXP worker stopped unexpectedly.")
        }
        let encoded = try Self.read(output, limit: Self.maxResponse)
        guard encoded.count <= Self.maxResponse,
              let response = try? JSONDecoder().decode(Response.self, from: encoded),
              response.rgba.count == request.rgba.count else {
            throw UXPHostError("The UXP command returned an invalid image.")
        }
        return response.rgba
    }

    private static func read(_ path: URL, limit: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: path)
        defer { try? handle.close() }
        return try handle.read(upToCount: limit + 1) ?? Data()
    }

    // dyld needs the sealed system paths and the OS cryptex on newer macOS releases.
    // In particular, the writable Data volume and the user's files are outside these rules.
    private static let profile = #"""
    (version 1)
    (deny default)
    (allow process-exec (literal (param "worker")))
    (allow file-read* file-test-existence file-map-executable
      (literal "/") (literal (param "worker"))
      (subpath "/System/Library") (subpath "/System/Cryptexes")
      (subpath "/System/Volumes/Preboot/Cryptexes")
      (subpath "/usr/lib") (subpath "/usr/share"))
    (allow sysctl-read)
    """#
}

private struct UXPHostError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
