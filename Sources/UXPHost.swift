import Darwin
import Foundation

struct UXPHost {
    private static let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    private static let timeout: DispatchTimeInterval = .seconds(12)

    let worker: URL

    init(worker: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PluginCraftUXPWorker")) {
        self.worker = worker
    }

    func apply(script: String, command: String, input: URL, output: URL) throws -> Bool {
        let image = try UXPPixels(input: input)
        let header = UXPWire.Header(script: script, command: command, width: image.width, height: image.height)
        let rgba = try execute(header, pixels: image.rgba)
        try image.save(rgba: rgba, output: output)
        return true
    }

    private func execute(_ header: UXPWire.Header, pixels: Data) throws -> Data {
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
        let input = folder.appendingPathComponent("request.bin")
        let output = folder.appendingPathComponent("response.rgba")
        let log = folder.appendingPathComponent("worker.log")
        try Data().write(to: input, options: .withoutOverwriting)
        try Self.writeRequest(header, pixels: pixels, to: input)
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
        let rgba = try Self.read(output, limit: pixels.count)
        guard rgba.count == pixels.count else {
            throw UXPHostError("The UXP command returned an invalid image.")
        }
        return rgba
    }

    private static func writeRequest(_ header: UXPWire.Header, pixels: Data, to path: URL) throws {
        let handle = try FileHandle(forWritingTo: path)
        defer { try? handle.close() }
        try UXPWire.write(header, pixels: pixels, to: handle)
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
