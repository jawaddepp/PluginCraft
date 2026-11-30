import AppKit
import ImageIO
import UniformTypeIdentifiers

struct FilterArchiveAdapter {
    let archive: URL

    static let version = "1.7.0"
    private static let team = "MFH3AKT65U"
    private static let packageMember = "Filter Archive for Affinity/Mac/Filter Archive for Affinity.pkg"

    func apply(input: URL, output: URL) throws -> Bool {
        guard archive.isFileURL, FileManager.default.isReadableFile(atPath: archive.path) else {
            throw AdapterError("Choose the original Filter-Archive-for-Affinity.zip download.")
        }
        let image = try LayerImage(png: input)
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("PluginCraft-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }

        let panel = try preparePanel(in: folder)
        let job = folder.appendingPathComponent("job", isDirectory: true)
        try files.createDirectory(at: job, withIntermediateDirectories: false)
        let hostVersion = Bundle(path: "/Applications/PhotoCraft.app")?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let info: [String: Any] = [
            "width": image.width, "height": image.height, "dpi": image.dpi, "depth": 8,
            "layerName": input.deletingPathExtension().lastPathComponent, "hostName": "PhotoCraft",
            "hostVersion": hostVersion, "pluginVersion": Self.version,
        ]
        try JSONSerialization.data(withJSONObject: info).write(to: job.appendingPathComponent("info.json"))
        try image.pixels.write(to: job.appendingPathComponent("source.raw"))

        let status = try run(panel.path, ["--job", job.path])
        if status == 3 { return false }
        guard status == 0 else {
            throw AdapterError("Filter Archive closed with exit status \(status).")
        }
        let result = job.appendingPathComponent("result.raw")
        guard files.fileExists(atPath: result.path) else {
            throw AdapterError("Filter Archive closed without returning an image.")
        }
        return try image.save(rawFile: result, to: output)
    }

    private func preparePanel(in folder: URL) throws -> URL {
        let pkg = folder.appendingPathComponent("Filter Archive.pkg")
        let expanded = folder.appendingPathComponent("expanded", isDirectory: true)
        try Data().write(to: pkg, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: pkg)
        defer { try? handle.close() }
        let size = try copyProcessOutput("/usr/bin/unzip", ["-p", archive.path, Self.packageMember], to: handle)
        guard size > 0 else { throw AdapterError("The ZIP does not contain the Filter Archive macOS installer.") }

        let signaturePath = folder.appendingPathComponent("signature.txt")
        try Data().write(to: signaturePath, options: .withoutOverwriting)
        let signatureOutput = try FileHandle(forWritingTo: signaturePath)
        defer { try? signatureOutput.close() }
        let signatureStatus = try run("/usr/sbin/pkgutil", ["--check-signature", pkg.path], stdout: signatureOutput)
        let signature = try String(contentsOf: signaturePath, encoding: .utf8)
        let signer = "1. Developer ID Installer: Gregory Ortiz (\(Self.team))"
        guard signatureStatus == 0,
              signature.contains("signed by a developer certificate issued by Apple for distribution"),
              signature.split(separator: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == signer }) else {
            throw AdapterError("The macOS installer does not have SesoHQ’s expected signature.")
        }
        guard try run("/usr/sbin/pkgutil", ["--expand-full", pkg.path, expanded.path]) == 0 else {
            throw AdapterError("The signed Filter Archive installer could not be unpacked.")
        }

        let app = expanded.appendingPathComponent("FilterArchivePlugin.pkg/Payload/Filter Archive.plugin/Contents/Helpers/Filter Archive Panel.app")
        let id = "com.sesohq.filterarchive.affinity.panel"
        let requirement = "=anchor apple generic and certificate leaf[subject.OU] = \"\(Self.team)\" and identifier \"\(id)\""
        guard try run("/usr/bin/codesign", ["--verify", "--strict", "-R\(requirement)", app.path]) == 0,
              let bundle = Bundle(url: app), bundle.bundleIdentifier == id,
              bundle.infoDictionary?["CFBundleShortVersionString"] as? String == Self.version,
              let executable = bundle.executableURL else {
            throw AdapterError("This integration requires SesoHQ’s signed Filter Archive panel version \(Self.version).")
        }
        return executable
    }
}

private struct AdapterError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private struct LayerImage {
    private static let maxPixels = 64_000_000
    private static let maxPNGBytes = 300 * 1024 * 1024

    let width: Int
    let height: Int
    let dpi: Double
    let pixels: Data

    init(png url: URL) throws {
        let data = try boundedRead(url, limit: Self.maxPNGBytes)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, h <= Self.maxPixels / w else {
            throw AdapterError("Filter Archive needs a single PNG image of at most 64 megapixels.")
        }
        guard let bitmap = NSBitmapImageRep(data: data), bitmap.bitsPerSample == 8,
              bitmap.colorSpace.colorSpaceModel == .rgb else {
            throw AdapterError("Filter Archive needs an 8-bit RGB layer.")
        }
        guard let rgb = bitmap.colorSpace == .sRGB ? bitmap : bitmap.converting(to: .sRGB, renderingIntent: .relativeColorimetric) else {
            throw AdapterError("Filter Archive could not convert this layer to sRGB.")
        }
        let stride = rgb.bitsPerPixel / 8
        let hasAlpha = rgb.hasAlpha
        guard let samples = rgb.bitmapData, rgb.bitsPerSample == 8, !rgb.isPlanar,
              rgb.pixelsWide == w, rgb.pixelsHigh == h, rgb.bytesPerRow >= w * stride,
              rgb.samplesPerPixel == (hasAlpha ? 4 : 3), stride == 4 || (stride == 3 && !hasAlpha) else {
            throw AdapterError("The image uses a pixel layout Filter Archive cannot read.")
        }

        let alphaFirst = hasAlpha && rgb.bitmapFormat.contains(.alphaFirst)
        let premultiplied = hasAlpha && !rgb.bitmapFormat.contains(.alphaNonpremultiplied)
        let colorOffset = alphaFirst ? 1 : 0
        let alphaOffset = alphaFirst ? 0 : 3
        let rowStride = rgb.bytesPerRow
        var rgba = Data(count: w * h * 4)
        rgba.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
            if hasAlpha && !alphaFirst && !premultiplied && stride == 4 {
                for y in 0..<h {
                    let row = UnsafeRawBufferPointer(start: samples.advanced(by: y * rowStride), count: w * 4)
                    storage[(y * w * 4)..<((y + 1) * w * 4)].copyBytes(from: row)
                }
                return
            }
            let output = storage.bindMemory(to: UInt8.self)
            for y in 0..<h {
                for x in 0..<w {
                    let source = y * rowStride + x * stride
                    let target = (y * w + x) * 4
                    let alpha = hasAlpha ? samples[source + alphaOffset] : 255
                    for channel in 0..<3 {
                        let value = samples[source + colorOffset + channel]
                        output[target + channel] = premultiplied && alpha > 0
                            ? UInt8(min(255, (Int(value) * 255 + Int(alpha) / 2) / Int(alpha)))
                            : value
                    }
                    output[target + 3] = alpha
                }
            }
        }
        width = w
        height = h
        dpi = properties[kCGImagePropertyDPIWidth] as? Double ?? 72
        pixels = rgba
    }

    func save(rawFile: URL, to output: URL) throws -> Bool {
        let data = try boundedRead(rawFile, limit: pixels.count)
        let png = NSMutableData()
        guard data.count == pixels.count, let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let writer = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw AdapterError("Filter Archive returned invalid pixels for this canvas.")
        }
        CGImageDestinationAddImage(writer, cgImage, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw AdapterError("The filtered PNG could not be encoded.") }
        try (png as Data).write(to: output, options: .withoutOverwriting)
        return true
    }
}

private func boundedRead(_ url: URL, limit: Int) throws -> Data {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    guard size <= UInt64(limit) else { throw AdapterError("\(url.lastPathComponent) exceeds the supported size.") }
    try handle.seek(toOffset: 0)
    let data = try handle.read(upToCount: Int(size) + 1) ?? Data()
    guard data.count == Int(size) else { throw AdapterError("\(url.lastPathComponent) changed while PluginCraft was reading it.") }
    return data
}

private func process(_ executable: String, _ arguments: [String], stdout: Any) -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: executable)
    child.arguments = arguments
    child.standardOutput = stdout
    return child
}

private func run(_ executable: String, _ arguments: [String], stdout: FileHandle = .nullDevice) throws -> Int32 {
    let child = process(executable, arguments, stdout: stdout)
    try child.run()
    child.waitUntilExit()
    return child.terminationStatus
}

private func copyProcessOutput(_ executable: String, _ arguments: [String], to handle: FileHandle) throws -> Int {
    let pipe = Pipe()
    let child = process(executable, arguments, stdout: pipe)
    try child.run()
    defer {
        if child.isRunning { child.terminate() }
        child.waitUntilExit()
    }
    var total = 0
    while let bytes = try pipe.fileHandleForReading.read(upToCount: 256 * 1024), !bytes.isEmpty {
        total += bytes.count
        guard total <= 96 * 1024 * 1024 else { throw AdapterError("The Filter Archive installer exceeds the supported size.") }
        try handle.write(contentsOf: bytes)
    }
    child.waitUntilExit()
    guard child.terminationStatus == 0 else { throw AdapterError("Could not extract the Filter Archive macOS installer.") }
    return total
}
