import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct UXPPixels {
    static let maxPixelCount = UXPWire.maxPixels
    private static let maxPNGBytes = 128 * 1_024 * 1_024

    let width: Int
    let height: Int
    let rgba: Data
    private let dpiWidth: Double
    private let dpiHeight: Double

    init(input: URL) throws {
        let data = try Self.readPNG(input)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, height <= Self.maxPixelCount / width else {
            throw UXPPixelError("CCX commands need a single PNG of at most \(Self.maxPixelCount.formatted()) pixels.")
        }
        guard let bitmap = NSBitmapImageRep(data: data), bitmap.bitsPerSample == 8,
              bitmap.colorSpace.colorSpaceModel == .rgb else {
            throw UXPPixelError("CCX commands need an 8-bit RGB layer.")
        }
        guard let rgb = bitmap.colorSpace == .sRGB ? bitmap : bitmap.converting(to: .sRGB, renderingIntent: .relativeColorimetric) else {
            throw UXPPixelError("PluginCraft could not convert this layer to sRGB.")
        }

        self.width = width
        self.height = height
        dpiWidth = Self.dpi(properties[kCGImagePropertyDPIWidth])
        dpiHeight = Self.dpi(properties[kCGImagePropertyDPIHeight])
        rgba = try Self.readRGBA(rgb, width: width, height: height)
    }

    func save(rgba: Data, output: URL) throws {
        let png = NSMutableData()
        guard output.isFileURL, rgba.count == self.rgba.count,
              let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let writer = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw UXPPixelError("The CCX command returned invalid pixels for this canvas.")
        }
        let properties = [kCGImagePropertyDPIWidth: dpiWidth, kCGImagePropertyDPIHeight: dpiHeight] as CFDictionary
        CGImageDestinationAddImage(writer, image, properties)
        guard CGImageDestinationFinalize(writer), png.length <= Self.maxPNGBytes else {
            throw UXPPixelError("The filtered PNG could not be encoded.")
        }
        try (png as Data).write(to: output, options: .withoutOverwriting)
    }

    private static func readRGBA(_ bitmap: NSBitmapImageRep, width: Int, height: Int) throws -> Data {
        let stride = bitmap.bitsPerPixel / 8
        let hasAlpha = bitmap.hasAlpha
        let rowStride = bitmap.bytesPerRow
        guard let samples = bitmap.bitmapData, bitmap.bitsPerSample == 8, !bitmap.isPlanar,
              bitmap.pixelsWide == width, bitmap.pixelsHigh == height, rowStride >= width * stride,
              bitmap.samplesPerPixel == (hasAlpha ? 4 : 3), stride == 4 || (stride == 3 && !hasAlpha) else {
            throw UXPPixelError("The layer uses an unsupported pixel layout.")
        }

        let alphaFirst = hasAlpha && bitmap.bitmapFormat.contains(.alphaFirst)
        let premultiplied = hasAlpha && !bitmap.bitmapFormat.contains(.alphaNonpremultiplied)
        let colorOffset = alphaFirst ? 1 : 0
        let alphaOffset = alphaFirst ? 0 : 3
        let rowBytes = width * 4
        var rgba = Data(count: rowBytes * height)
        rgba.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
            if hasAlpha && !alphaFirst && !premultiplied {
                for y in 0..<height {
                    let start = y * rowBytes
                    let row = UnsafeRawBufferPointer(start: samples.advanced(by: y * rowStride), count: rowBytes)
                    storage[start..<(start + rowBytes)].copyBytes(from: row)
                }
                return
            }
            let output = storage.bindMemory(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    let source = y * rowStride + x * stride
                    let target = y * rowBytes + x * 4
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
        return rgba
    }

    private static func readPNG(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw UXPPixelError("PluginCraft needs a local PNG file.") }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw UXPPixelError("The layer PNG could not be opened.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= Self.maxPNGBytes else {
            throw UXPPixelError("The layer PNG must be a regular file of at most 128 MiB.")
        }
        let size = Int(metadata.st_size)
        let data = try handle.read(upToCount: size + 1) ?? Data()
        guard data.count == size else { throw UXPPixelError("The layer PNG changed while PluginCraft was reading it.") }
        return data
    }

    private static func dpi(_ property: Any?) -> Double {
        guard let value = property as? Double, value.isFinite, value > 0 else { return 72 }
        return value
    }
}

private struct UXPPixelError: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}
