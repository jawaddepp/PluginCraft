// Offscreen checks for the color wheel in Sources/PanelColorPicker.swift: the ring and plane
// bitmaps, the wheel view drawn into a bitmap, the editor's controls driven directly, and its
// layout. It creates views but no window, panel or sheet, and sends no system input. With a
// directory argument it also writes light and dark renderings of the editor as PNG files.
//
//   out=$(mktemp -d) && xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
//     -target "$(uname -m)-apple-macos13.0" Sources/PanelColorPicker.swift Tests/PanelColorWheelDrawing.swift \
//     -o "$out/PanelColorWheelDrawing" && "$out/PanelColorWheelDrawing" [png-directory]

import AppKit

@MainActor
private var failures = 0

@MainActor
private func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL line \(line): \(message)")
    }
}

/// Unpremultiplied 8-bit RGBA of an sRGB bitmap, read through a context we own.
private struct Pixels {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return nil }
        bytes = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    /// The pixel at a column and a row counted from the top.
    func rgba(_ column: Int, _ row: Int) -> (Double, Double, Double, Double) {
        let offset = (row * width + column) * 4
        let alpha = Double(bytes[offset + 3])
        guard alpha > 0 else { return (0, 0, 0, 0) }
        return (Double(bytes[offset]) * 255 / alpha, Double(bytes[offset + 1]) * 255 / alpha,
                Double(bytes[offset + 2]) * 255 / alpha, alpha)
    }
}

private func close(_ pixel: (Double, Double, Double, Double), _ expected: PanelRGBColor, _ tolerance: Double) -> Bool {
    abs(pixel.0 - expected.red) <= tolerance && abs(pixel.1 - expected.green) <= tolerance
        && abs(pixel.2 - expected.blue) <= tolerance
}

@MainActor
private func checkArt() {
    let side = 560
    let outer = 266.3, inner = 226.3, mid = (outer + inner) / 2
    guard let ring = PanelColorWheelArt.ringImage(pixelSide: side, outerRadius: outer, innerRadius: inner),
          let pixels = Pixels(ring) else { return check(false, "ring image") }
    check(ring.colorSpace?.name == CGColorSpace.sRGB && ring.width == side, "ring is sRGB at the asked size")
    let center = Double(side) / 2
    for hue in stride(from: 0.0, to: 360, by: 15) {
        let angle = hue * .pi / 180
        let column = Int(center + mid * sin(angle)), row = Int(center - mid * cos(angle))
        let pixel = pixels.rgba(column, row)
        // The sample is up to half a pixel from the exact angle: about 0.15 degrees at this radius.
        let expected = PanelHSB(hue: hue, saturation: 1, brightness: 1).color
        check(pixel.3 == 255 && close(pixel, expected, 2), "ring at \(hue) degrees is \(expected): \(pixel)")
    }
    check(pixels.rgba(side / 2, side / 2).3 == 0 && pixels.rgba(0, 0).3 == 0 && pixels.rgba(side - 1, side - 1).3 == 0,
          "inside and outside the ring are transparent")
    let edge = pixels.rgba(side / 2, Int(center - outer))
    check(edge.3 > 0 && edge.3 < 255, "the outer edge is antialiased: \(edge.3)")

    guard let plane = PanelColorWheelArt.planeImage(hue: 210, pixelWidth: 300, pixelHeight: 300),
          let tones = Pixels(plane) else { return check(false, "plane image") }
    let samples: [(Int, Int)] = [(0, 0), (299, 0), (0, 299), (299, 299), (150, 150), (60, 210), (240, 30)]
    for (column, row) in samples {
        let expected = PanelHSB(hue: 210, saturation: (Double(column) + 0.5) / 300,
                                brightness: 1 - (Double(row) + 0.5) / 300).color
        check(close(tones.rgba(column, row), expected, 0.51), "plane at \(column), \(row) is \(expected): \(tones.rgba(column, row))")
    }
    check(close(tones.rgba(0, 0), try! PanelRGBColor(red: 255, green: 255, blue: 255), 2)
          && close(tones.rgba(299, 0), try! PanelRGBColor(red: 0, green: 128, blue: 255), 2)
          && close(tones.rgba(150, 299), try! PanelRGBColor(red: 0, green: 0, blue: 0), 2),
          "plane corners: white, pure hue at the top right, black at the bottom")
    check(PanelColorWheelArt.planeImage(hue: 0, pixelWidth: 0, pixelHeight: 10) == nil, "an empty plane is refused")
}

/// Draws `view` and its subviews into a 2x sRGB bitmap without a window.
@MainActor
private func render(_ view: NSView, appearance: NSAppearance.Name) -> NSBitmapImageRep? {
    view.appearance = NSAppearance(named: appearance)
    view.layoutSubtreeIfNeeded()
    let size = view.bounds.size
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
        .retagging(with: .sRGB) else { return nil }
    rep.size = size
    view.cacheDisplay(in: view.bounds, to: rep)
    return rep
}

/// The window background behind the editor, as a sheet shows it.
@MainActor
private final class Backdrop: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}

@MainActor
private func checkWheelView() {
    let wheel = PanelColorWheel(side: 280, hsb: PanelHSB(hue: 0, saturation: 1, brightness: 1))
    guard let rep = render(wheel, appearance: .aqua), let image = rep.cgImage, let pixels = Pixels(image) else {
        return check(false, "wheel rendering")
    }
    check(pixels.width == 560, "wheel drawn at 2x: \(pixels.width)")
    let geometry = wheel.geometry
    // Away from the hue handle at the top, the ring shows the hue in each direction.
    for hue in [60.0, 120, 180, 240, 300] {
        let point = geometry.point(hue: hue, radius: geometry.ringMidRadius)
        let pixel = pixels.rgba(Int(point.x * 2), Int((280 - point.y) * 2))
        check(close(pixel, PanelHSB(hue: hue, saturation: 1, brightness: 1).color, 6), "drawn ring at \(hue): \(pixel)")
    }
    // The plane for red: white at the top left, red at the top right, black along the bottom.
    let plane = geometry.planeRect
    let inset: CGFloat = 3
    let corners: [(CGPoint, PanelRGBColor)] = [
        (CGPoint(x: plane.minX + inset, y: plane.maxY - inset), try! PanelRGBColor(red: 255, green: 255, blue: 255)),
        (CGPoint(x: plane.midX, y: plane.minY + inset), try! PanelRGBColor(red: 0, green: 0, blue: 0))
    ]
    for (point, expected) in corners {
        let pixel = pixels.rgba(Int(point.x * 2), Int((280 - point.y) * 2))
        check(close(pixel, expected, 12), "drawn plane at \(point) is \(expected): \(pixel)")
    }
    // The tone handle at the top right corner draws a white ring with a dark outline over red.
    let handle = geometry.point(saturation: 1, brightness: 1)
    let ringPixel = pixels.rgba(Int((handle.x - PanelColorWheelGeometry.toneHandleRadius + 1.25) * 2), Int((280 - handle.y) * 2))
    check(ringPixel.0 > 230 && ringPixel.1 > 230 && ringPixel.2 > 230, "the tone handle has a white ring: \(ringPixel)")
    // The center is transparent between the plane and the ring.
    let gap = pixels.rgba(Int(geometry.center.x * 2), Int((280 - (geometry.center.y + geometry.innerRadius - 4)) * 2))
    check(gap.3 == 0, "the gap inside the ring is transparent: \(gap)")
}

@MainActor
private func checkEditor(pngDirectory: String?) throws {
    let initial = try PanelRGBColor(red: 12.5, green: 200.25, blue: 85.0 / 3)
    let editor = PanelColorEditor(initial: initial, title: "Retouch Panel")
    var chosen: [PanelRGBColor] = []
    var cancels = 0
    editor.onConfirm = { chosen.append($0) }
    editor.onCancel = { cancels += 1 }

    // OK with nothing touched returns the exact fractional channels.
    editor.confirm(nil)
    check(chosen == [initial], "untouched OK is exact: \(chosen)")
    check(editor.fields[.red]?.stringValue == "12.5" && editor.fields[.hex]?.stringValue == "0DC81C"
          && editor.fields[.hue]?.stringValue == PanelColorDraft.hueText(PanelHSB(initial).hue), "initial fields")
    check(!editor.resetButton.isEnabled, "Reset is off until something changes")

    // A drag on the ring updates the draft, the fields and the wheel continuously.
    let geometry = editor.wheel.geometry
    editor.wheel.beginDrag(at: geometry.point(hue: 200, radius: geometry.ringMidRadius))
    editor.wheel.continueDrag(at: geometry.point(hue: 250, radius: geometry.ringMidRadius))
    check(abs(editor.draft.hsb.hue - 250) < 1e-9 && editor.wheel.hsb == editor.draft.hsb, "ring drag: \(editor.draft.hsb)")
    check(editor.fields[.hue]?.stringValue == "250" && editor.fields[.hex]?.stringValue == editor.draft.color.hex,
          "fields follow the ring")
    editor.wheel.endDrag()
    check(editor.resetButton.isEnabled, "Reset is on after a change")

    // A press on the plane, then a drag beyond its corner, clamps to full saturation and brightness.
    editor.wheel.beginDrag(at: geometry.center)
    check(abs(editor.draft.hsb.saturation - 0.5) < 1e-9 && abs(editor.draft.hsb.brightness - 0.5) < 1e-9, "plane press")
    editor.wheel.continueDrag(at: CGPoint(x: 999, y: 999))
    editor.wheel.endDrag()
    check(abs(editor.draft.hsb.hue - 250) < 1e-9 && editor.draft.hsb.saturation == 1 && editor.draft.hsb.brightness == 1,
          "plane drag clamps and keeps the hue: \(editor.draft.hsb)")
    check(editor.fields[.saturation]?.stringValue == "100" && editor.fields[.brightness]?.stringValue == "100", "tone fields")

    // Keys on the ring and the plane step and wrap.
    editor.wheel.stepHue(by: 120)
    check(abs(editor.draft.hsb.hue - 10) < 1e-9, "hue steps wrap through red: \(editor.draft.hsb.hue)")
    editor.wheel.stepTone(saturation: 0.25, brightness: -0.25)
    check(editor.draft.hsb.saturation == 1 && abs(editor.draft.hsb.brightness - 0.75) < 1e-12, "tone steps clamp")

    // A silent field edit counts at OK; OK returns what the wheel shows, as whole channels.
    editor.fields[.hue]?.stringValue = "120"
    editor.confirm(nil)
    let green = PanelHSB(hue: 120, saturation: 1, brightness: 0.75).color.wholeChannels
    check(chosen.last == green && editor.wheel.hsb.hue == 120, "silent hue edit then OK: \(String(describing: chosen.last))")

    // An invalid entry blocks OK and is reported; it is not clamped.
    editor.fields[.saturation]?.stringValue = "140"
    editor.confirm(nil)
    check(chosen.count == 2 && editor.draft.errors[.saturation] == PanelColorDraft.percentRangeMessage
          && editor.fields[.saturation]?.textColor == .systemRed, "invalid entry blocks OK")

    // Reset returns the exact initial color; Cancel reports once per press and changes nothing.
    editor.reset(nil)
    editor.confirm(nil)
    check(chosen.last == initial && editor.draft.isValid && !editor.resetButton.isEnabled, "reset then OK is exact")
    editor.cancel(nil)
    check(cancels == 1 && chosen.count == 3, "cancel")

    // Layout: within the asked size, nothing outside the content or overlapping the wheel.
    let backdrop = Backdrop()
    let content = editor.view
    content.translatesAutoresizingMaskIntoConstraints = false
    backdrop.addSubview(content)
    NSLayoutConstraint.activate([
        content.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
        content.topAnchor.constraint(equalTo: backdrop.topAnchor),
        content.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor)
    ])
    backdrop.layoutSubtreeIfNeeded()
    let size = backdrop.fittingSize
    backdrop.setFrameSize(size)
    backdrop.layoutSubtreeIfNeeded()
    check((560...620).contains(size.width) && (340...460).contains(size.height), "editor size \(size)")
    check(editor.wheel.frame.width == 280 && editor.wheel.frame.height == 280, "wheel size \(editor.wheel.frame)")
    for subview in content.subviews {
        check(content.bounds.contains(subview.frame), "\(type(of: subview)) inside the content: \(subview.frame)")
        if subview !== editor.wheel {
            check(!subview.frame.intersects(editor.wheel.frame), "\(type(of: subview)) clear of the wheel: \(subview.frame)")
        }
    }
    func labels(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { subview -> [NSTextField] in
            if let label = subview as? NSTextField, !label.isEditable { return [label] }
            return labels(in: subview)
        }
    }
    for label in labels(in: content) where label.stringValue != "Retouch Panel" && !label.stringValue.isEmpty {
        check(label.frame.width >= label.intrinsicContentSize.width - 0.5, "label \(label.stringValue) is not clipped: \(label.frame.width)")
    }
    for (field, control) in editor.fields {
        check(control.frame.width >= control.intrinsicContentSize.width - 1 || control.stringValue.isEmpty,
              "\(field.name) field fits its text")
    }
    check(editor.okButton.keyEquivalent == "\r" && editor.cancelButton.keyEquivalent == "\u{1b}", "default and cancel keys")
    var seen: [ObjectIdentifier] = []
    var view: NSView? = editor.wheel.ring
    while let current = view, !seen.contains(ObjectIdentifier(current)) {
        seen.append(ObjectIdentifier(current))
        view = current.nextKeyView
    }
    check(seen.count == 12 && view === editor.wheel.ring, "keyboard order visits wheel, fields and buttons once: \(seen.count)")
    check(editor.wheel.ring.accessibilityRole() == .slider && editor.wheel.ring.accessibilityLabel() == "Hue"
          && editor.wheel.plane.accessibilityChildren()?.count == 2, "wheel accessibility")
    let saturation = editor.wheel.plane.saturationElement
    check(saturation.accessibilityLabel() == "Saturation" && saturation.accessibilityRole() == .slider
          && saturation.accessibilityValueDescription() == "\(PanelColorDraft.percentText(editor.draft.hsb.saturation)) percent",
          "saturation accessibility")
    let before = editor.draft.hsb.saturation
    _ = saturation.accessibilityPerformDecrement()
    check(abs(editor.draft.hsb.saturation - max(before - 0.1, 0)) < 1e-12, "saturation decrement")

    editor.reset(nil)
    editor.wheel.beginDrag(at: geometry.point(hue: 28, radius: geometry.ringMidRadius))
    editor.wheel.endDrag()
    editor.wheel.beginDrag(at: geometry.point(saturation: 0.72, brightness: 0.86))
    editor.wheel.endDrag()
    for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        guard let rep = render(backdrop, appearance: appearance) else { check(false, "\(name) rendering"); continue }
        if let pngDirectory, let data = rep.representation(using: .png, properties: [:]) {
            let url = URL(fileURLWithPath: pngDirectory).appendingPathComponent("color-wheel-\(name).png")
            try data.write(to: url)
            print("wrote \(url.path)")
        }
    }
    editor.tearDown()
    editor.confirm(nil)
    editor.wheel.stepHue(by: 10)
    check(chosen.count == 3, "a torn-down editor reports nothing")
}

@main
struct PanelColorWheelDrawing {
    @MainActor
    static func main() async {
        let arguments = CommandLine.arguments.dropFirst()
        do {
            checkArt()
            checkWheelView()
            try checkEditor(pngDirectory: arguments.first)
        } catch {
            failures += 1
            print("FAIL: \(error)")
        }
        if failures > 0 {
            print("\(failures) color wheel drawing check(s) failed")
            exit(1)
        }
        print("PanelColorWheelDrawing: all checks passed")
    }
}
