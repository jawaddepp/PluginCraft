// Headless checks for Sources/PanelColorPicker.swift: request validation, color conversion, HSV
// conversion, wheel hit mapping and drags, strict channel, HSB and hexadecimal entry, the sheet's
// draft model, and the resolve-once session logic with a fake presenter. It creates no view,
// window, panel or sheet and sends no input. Tests/PanelColorWheelDrawing.swift draws the wheel
// and the editor offscreen; the sheet itself needs a separate desktop-session fixture.
//
//   out=$(mktemp -d) && xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
//     -target "$(uname -m)-apple-macos13.0" Sources/PanelColorPicker.swift Tests/PanelColorPickerLogic.swift \
//     -o "$out/PanelColorPickerLogic" && "$out/PanelColorPickerLogic"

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

@MainActor
private func throwsError(_ message: String, line: Int = #line, _ work: () throws -> Void) {
    do {
        try work()
        check(false, "expected an error: \(message)", line: line)
    } catch {}
}

@MainActor
private final class FakePresenter: PanelColorPresenting {
    var presented: [PanelRGBColor] = []
    var dismissals = 0
    var failure: (any Error)?
    var finish: (@MainActor (PanelColorPresentationEnd) -> Void)?

    func present(initial: PanelRGBColor, finish: @escaping @MainActor (PanelColorPresentationEnd) -> Void) throws {
        if let failure { throw failure }
        presented.append(initial)
        self.finish = finish
    }

    func dismiss() { dismissals += 1 }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<1_000 where !condition() { await Task.yield() }
}

@MainActor
private func checkRequests() throws {
    let request = try PanelColorPickerRequest(["id": 7, "red": 12.5, "green": 0, "blue": 255])
    let expected = try PanelRGBColor(red: 12.5, green: 0, blue: 255)
    check(request.id == 7 && request.initial == expected, "valid request")
    let negativeZero = try PanelRGBColor(red: -0.0, green: 1, blue: 2)
    check(negativeZero.red == 0 && negativeZero.red.sign == .plus, "-0 is reported as 0")

    throwsError("boolean channel") { _ = try PanelColorPickerRequest(["id": 1, "red": true, "green": 0, "blue": 0]) }
    throwsError("boolean id") { _ = try PanelColorPickerRequest(["id": true, "red": 0, "green": 0, "blue": 0]) }
    throwsError("string channel") { _ = try PanelColorPickerRequest(["id": 1, "red": "12", "green": 0, "blue": 0]) }
    throwsError("NaN") { _ = try PanelColorPickerRequest(["id": 1, "red": Double.nan, "green": 0, "blue": 0]) }
    throwsError("infinity") { _ = try PanelColorPickerRequest(["id": 1, "red": 0, "green": Double.infinity, "blue": 0]) }
    throwsError("above range") { _ = try PanelColorPickerRequest(["id": 1, "red": 0, "green": 0, "blue": 255.0001]) }
    throwsError("below range") { _ = try PanelColorPickerRequest(["id": 1, "red": -0.5, "green": 0, "blue": 0]) }
    throwsError("missing field") { _ = try PanelColorPickerRequest(["id": 1, "red": 0, "green": 0]) }
    throwsError("grain is translated by the runtime") { _ = try PanelColorPickerRequest(["id": 1, "red": 0, "grain": 0, "blue": 0]) }
    throwsError("extra alpha") { _ = try PanelColorPickerRequest(["id": 1, "red": 0, "green": 0, "blue": 0, "alpha": 1]) }
    throwsError("fractional id") { _ = try PanelColorPickerRequest(["id": 1.5, "red": 0, "green": 0, "blue": 0]) }
    throwsError("zero id") { _ = try PanelColorPickerRequest(["id": 0, "red": 0, "green": 0, "blue": 0]) }
    throwsError("large id") { _ = try PanelColorPickerRequest(["id": Int(Int32.max) + 1, "red": 0, "green": 0, "blue": 0]) }
    throwsError("null channel") { _ = try PanelColorPickerRequest(["id": 1, "red": NSNull(), "green": 0, "blue": 0]) }
}

@MainActor
private func checkConversion() throws {
    let initial = try PanelRGBColor(red: 12.5, green: 200.25, blue: 0)
    let back = try PanelRGBColor(converting: initial.nsColor)
    check(abs(back.red - 12.5) < 1e-6 && abs(back.green - 200.25) < 1e-6 && back.blue == 0, "fractions round-trip: \(back)")

    let p3 = NSColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1)
    let mapped = try PanelRGBColor(converting: p3)
    check(PanelRGBColor.channelRange.contains(mapped.red) && mapped.red > 254 && mapped.green >= 0 && mapped.blue >= 0,
          "wide-gamut red maps into sRGB 0...255: \(mapped)")

    let gray = try PanelRGBColor(converting: NSColor(calibratedWhite: 0.5, alpha: 1))
    check(gray.red > 0 && gray.red < 255 && abs(gray.red - gray.green) < 1e-6, "gray converts to equal RGB: \(gray)")

    let pattern = NSColor(patternImage: NSImage(size: NSSize(width: 1, height: 1)))
    throwsError("pattern colors are not RGB") { _ = try PanelRGBColor(converting: pattern) }

    check(initial.spokenDescription == "Red 12.5, Green 200.3, Blue 0", "readout: \(initial.spokenDescription)")
    check(PanelRGBColor.format(254.96) == "255", "readout rounds to one decimal")

    let chosen = PanelColorPickerOutcome.chosen(initial).reply(id: 9)
    check(Set(chosen.keys) == ["id", "state", "red", "green", "blue"] && chosen["state"] as? String == "chosen"
          && chosen["red"] as? Double == 12.5 && chosen["id"] as? Int == 9, "chosen reply")
    let cancelled = PanelColorPickerOutcome.cancelled.reply(id: 9)
    check(Set(cancelled.keys) == ["id", "state"] && cancelled["state"] as? String == "cancelled", "cancelled reply")
}

@MainActor
private func channelError(_ text: String) -> String? {
    do { _ = try PanelColorDraft.parseChannel(text); return nil } catch { return error.message }
}

@MainActor
private func checkEntry() throws {
    let accepted: [(String, Double)] = [("0", 0), ("255", 255), ("12.5", 12.5), (" 7 ", 7), ("5.", 5),
                                        (".5", 0.5), ("007", 7), ("254.9999", 254.9999), ("255.000", 255)]
    for (text, value) in accepted {
        check((try? PanelColorDraft.parseChannel(text)) == value, "channel \"\(text)\" reads as \(value)")
    }
    let syntax = PanelColorDraft.channelSyntaxMessage
    let range = PanelColorDraft.channelRangeMessage
    let refused: [(String, String)] = [
        ("", PanelColorDraft.emptyChannelMessage), ("  ", PanelColorDraft.emptyChannelMessage),
        ("-1", syntax), ("-0", syntax), ("+1", syntax), ("1e2", syntax), ("12,5", syntax), ("1.2.3", syntax),
        (".", syntax), ("nan", syntax), ("inf", syntax), ("0x10", syntax), ("\u{FF11}\u{FF12}", syntax),
        ("1 2", syntax), ("256", range), ("255.0001", range), (String(repeating: "9", count: 400), range)
    ]
    for (text, message) in refused {
        let actual = channelError(text) ?? "accepted"
        check(actual == message, "channel \"\(text)\" is refused with \(message): \(actual)")
    }

    let hexes: [(String, [Double])] = [("1A2B3C", [26, 43, 60]), ("#1a2b3c", [26, 43, 60]),
                                       (" ff0000 ", [255, 0, 0]), ("000000", [0, 0, 0])]
    for (text, channels) in hexes {
        let color = try? PanelColorDraft.parseHex(text)
        check(color.map { [$0.red, $0.green, $0.blue] } == channels, "hex \"\(text)\" reads as \(channels)")
    }
    for text in ["", "FFF", "#FFF", "FFFFFFF", "GG0000", "##123456", "12 456", "0x1234", "\u{FF11}23456", "#"] {
        throwsError("hex \"\(text)\"") { _ = try PanelColorDraft.parseHex(text) }
    }

    check(PanelColorDraft.text(for: 12) == "12" && PanelColorDraft.text(for: 12.5) == "12.5"
          && PanelColorDraft.text(for: 85.0 / 3) == "28.3333" && PanelColorDraft.text(for: 0) == "0",
          "field text formatting")
    check(try PanelRGBColor(red: 12.5, green: 254.5, blue: 0.4).hex == "0DFF00", "hex rounds to whole channels")
}

@MainActor
private func checkDraft() throws {
    let initial = try PanelRGBColor(red: 12.5, green: 200.25, blue: 85.0 / 3)
    var draft = PanelColorDraft(initial: initial)
    check(draft.color == initial && draft.isValid, "draft starts with the exact initial color")
    var silentEdit = PanelColorDraft(initial: initial)
    var display = silentEdit.texts
    display[.red] = "7.25"
    silentEdit.reconcile(display)
    check(silentEdit.color.red == 7.25 && silentEdit.color.green == initial.green && silentEdit.color.blue == initial.blue,
          "a silent channel edit was reverted by the unchanged hex display")
    check(draft.texts[.red] == "12.5" && draft.texts[.green] == "200.25" && draft.texts[.blue] == "28.3333"
          && draft.texts[.hex] == "0DC81C", "initial texts: \(draft.texts)")

    // Leaving a field as it is, or editing another one, keeps the exact fractional channels.
    draft.edit(.blue, text: "28.3333")
    draft.edit(.hex, text: "0DC81C")
    check(draft.color == initial, "unchanged text keeps the exact color")
    draft.edit(.green, text: "10")
    check(draft.color.red == 12.5 && draft.color.green == 10 && draft.color.blue == 85.0 / 3,
          "editing green keeps red and blue exact: \(draft.color)")
    check(draft.texts[.hex] == "0D0A1C", "hex follows a channel edit")

    // Invalid text is reported and changes nothing; it is not clamped.
    let before = draft.color
    draft.edit(.red, text: "300")
    check(draft.color == before && draft.errors[.red] == PanelColorDraft.channelRangeMessage && !draft.isValid,
          "out-of-range text is refused, not clamped")
    check(draft.firstError?.field == .red && draft.texts[.red] == "300", "the typed text and its error remain")
    draft.edit(.red, text: "300.5")
    draft.edit(.red, text: "40.75")
    check(draft.isValid && draft.color.red == 40.75, "a valid edit clears the error: \(draft.color)")

    draft.edit(.hex, text: "12345")
    check(draft.errors[.hex] == PanelColorDraft.hexMessage && draft.color.red == 40.75, "short hex is refused")
    draft.edit(.red, text: "abc")
    check(draft.firstError?.field == .red && draft.errors.count == 2, "both refused entries stay reported")
    check(draft.texts[.hex] == "12345" && draft.color.red == 40.75, "refused entries keep the text and the color")
    draft.edit(.hex, text: "#ff8000")
    let orange = try PanelRGBColor(red: 255, green: 128, blue: 0)
    check(draft.isValid && draft.color == orange
          && draft.texts[.red] == "255" && draft.texts[.green] == "128" && draft.texts[.blue] == "0",
          "a valid hex sets every channel and clears channel errors")

    draft.edit(.blue, text: "")
    check(draft.errors[.blue] == PanelColorDraft.emptyChannelMessage, "an empty channel is refused")
    draft.moveTone(saturation: 1, brightness: 0.5)
    check(draft.isValid && draft.texts[.blue] == "0" && draft.texts[.brightness] == "50" && draft.texts[.hex] == "804000",
          "moving the wheel rewrites the channels and clears their errors: \(draft.texts)")
}

private func near(_ a: Double, _ b: Double, _ tolerance: Double = 1e-9) -> Bool { abs(a - b) <= tolerance }

private func near(_ a: PanelRGBColor, _ b: PanelRGBColor, _ tolerance: Double = 1e-9) -> Bool {
    near(a.red, b.red, tolerance) && near(a.green, b.green, tolerance) && near(a.blue, b.blue, tolerance)
}

private func near(_ a: PanelHSB, hue: Double, saturation: Double, brightness: Double,
                  _ tolerance: Double = 1e-9) -> Bool {
    near(a.hue, hue, tolerance) && near(a.saturation, saturation, tolerance) && near(a.brightness, brightness, tolerance)
}

private func near(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat = 1e-9) -> Bool {
    abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
}

@MainActor
private func checkHSB() throws {
    // Known values: the six primaries and secondaries, a muted color, gray, white and black.
    let known: [(PanelRGBColor, Double, Double, Double)] = [
        (try PanelRGBColor(red: 255, green: 0, blue: 0), 0, 1, 1),
        (try PanelRGBColor(red: 255, green: 255, blue: 0), 60, 1, 1),
        (try PanelRGBColor(red: 0, green: 255, blue: 0), 120, 1, 1),
        (try PanelRGBColor(red: 0, green: 255, blue: 255), 180, 1, 1),
        (try PanelRGBColor(red: 0, green: 0, blue: 255), 240, 1, 1),
        (try PanelRGBColor(red: 255, green: 0, blue: 255), 300, 1, 1),
        (try PanelRGBColor(red: 128, green: 64, blue: 32), 20, 0.75, 128.0 / 255),
        (try PanelRGBColor(red: 102, green: 153, blue: 204), 210, 0.5, 0.8),
        (try PanelRGBColor(red: 255, green: 0, blue: 1), 360 - 60.0 / 255, 1, 1),
        (try PanelRGBColor(red: 128, green: 128, blue: 128), 0, 0, 128.0 / 255),
        (try PanelRGBColor(red: 255, green: 255, blue: 255), 0, 0, 1),
        (try PanelRGBColor(red: 0, green: 0, blue: 0), 0, 0, 0)
    ]
    for (color, hue, saturation, brightness) in known {
        let hsb = PanelHSB(color)
        check(near(hsb, hue: hue, saturation: saturation, brightness: brightness), "HSB of \(color): \(hsb)")
        check(near(PanelHSB(hue: hue, saturation: saturation, brightness: brightness).color, color, 1e-9),
              "RGB of \(hue), \(saturation), \(brightness)")
    }
    check(PanelHSB(hue: 210, saturation: 0.5, brightness: 0.8).color.wholeChannels
          == (try PanelRGBColor(red: 102, green: 153, blue: 204)), "whole channels of a known HSB")

    // Hue wraps into 0..<360; saturation and brightness clamp; non-finite values become 0.
    let wraps: [(Double, Double)] = [(360, 0), (-30, 330), (725, 5), (-360, 0), (-1e-14, 0), (359.5, 359.5),
                                     (Double.nan, 0), (Double.infinity, 0)]
    for (input, expected) in wraps {
        let wrapped = PanelHSB.wrappedHue(input)
        check(wrapped == expected && wrapped.sign == .plus && wrapped < 360, "hue \(input) wraps to \(expected): \(wrapped)")
    }
    let clamped = PanelHSB(hue: 10, saturation: 1.5, brightness: -0.0)
    check(clamped.saturation == 1 && clamped.brightness == 0 && clamped.brightness.sign == .plus, "clamped HSB")

    // Gray has no hue and black has no hue or saturation: the previous ones are kept.
    let previous = PanelHSB(hue: 200, saturation: 0.6, brightness: 0.5)
    let gray = PanelHSB(try PanelRGBColor(red: 64, green: 64, blue: 64), keeping: previous)
    check(near(gray, hue: 200, saturation: 0, brightness: 64.0 / 255), "gray keeps the hue: \(gray)")
    let black = PanelHSB(try PanelRGBColor(red: 0, green: 0, blue: 0), keeping: previous)
    check(near(black, hue: 200, saturation: 0.6, brightness: 0), "black keeps hue and saturation: \(black)")
    check(PanelHSB(try PanelRGBColor(red: 0, green: 0, blue: 0)) == PanelHSB(hue: 0, saturation: 0, brightness: 0),
          "black without a previous position")
    check(near(PanelHSB(try PanelRGBColor(red: 10, green: 200, blue: 30), keeping: previous).hue, (20.0 / 190 + 2) * 60),
          "a colored value ignores the previous hue")

    // Round trips: every RGB on a grid (with fractions) and every HSB on a grid (non-degenerate).
    var worstRGB = 0.0
    for red in stride(from: 0.0, through: 255, by: 17) {
        for green in stride(from: 0.0, through: 255, by: 17) {
            for blue in stride(from: 0.25, through: 255, by: 15.75) {
                let color = try PanelRGBColor(red: red, green: green, blue: blue)
                let back = PanelHSB(color).color
                worstRGB = max(worstRGB, abs(back.red - red), abs(back.green - green), abs(back.blue - blue))
            }
        }
    }
    check(worstRGB < 1e-9, "RGB to HSB to RGB round trip error \(worstRGB)")
    var worstHSB = 0.0
    for hue in stride(from: 0.0, to: 360, by: 7.5) {
        for saturation in stride(from: 0.05, through: 1, by: 0.05) {
            for brightness in stride(from: 0.05, through: 1, by: 0.05) {
                let back = PanelHSB(PanelHSB(hue: hue, saturation: saturation, brightness: brightness).color)
                let hueError = min(abs(back.hue - hue), 360 - abs(back.hue - hue))
                worstHSB = max(worstHSB, hueError / 360, abs(back.saturation - saturation),
                               abs(back.brightness - brightness))
            }
        }
    }
    check(worstHSB < 1e-9, "HSB to RGB to HSB round trip error \(worstHSB)")
}

@MainActor
private func checkGeometry() {
    let geometry = PanelColorWheelGeometry(side: 280)
    let center = geometry.center
    let mid = geometry.ringMidRadius
    check(geometry.outerRadius + PanelColorWheelGeometry.ringHandleRadius - PanelColorWheelGeometry.ringWidth / 2
          <= 140, "the hue handle fits in the wheel")
    let corner = CGPoint(x: geometry.planeRect.maxX, y: geometry.planeRect.maxY)
    check(geometry.distanceFromCenter(corner) < geometry.innerRadius, "the plane fits inside the ring")
    check(geometry.planeRect.width >= 150, "the plane is generous: \(geometry.planeRect)")

    // Red at the top, hues increasing clockwise, in a y-up coordinate space.
    let directions: [(CGPoint, Double)] = [
        (CGPoint(x: center.x, y: center.y + mid), 0), (CGPoint(x: center.x + mid, y: center.y), 90),
        (CGPoint(x: center.x, y: center.y - mid), 180), (CGPoint(x: center.x - mid, y: center.y), 270),
        (CGPoint(x: center.x + 1, y: center.y + 100), atan2(1, 100) * 180 / .pi),
        (CGPoint(x: center.x - 1, y: center.y + 100), 360 - atan2(1, 100) * 180 / .pi)
    ]
    for (point, hue) in directions {
        check(near(geometry.hue(at: point) ?? -1, hue, 1e-9), "hue at \(point) is \(hue): \(String(describing: geometry.hue(at: point)))")
    }
    for hue in stride(from: 0.0, to: 360, by: 22.5) {
        check(near(geometry.hue(at: geometry.point(hue: hue, radius: mid)) ?? -1, hue, 1e-9), "hue \(hue) round trip")
    }
    check(geometry.hue(at: center) == nil && geometry.hue(at: CGPoint(x: center.x + 1, y: center.y + 1)) == nil,
          "the center has no hue")
    check(near(geometry.point(hue: 360, radius: mid), geometry.point(hue: 0, radius: mid), 1e-9), "360 is red")

    // Regions: the plane, the ring, outside the ring, and the gaps between them go to the nearer one.
    check(geometry.region(at: center) == .plane, "center is the plane")
    check(geometry.region(at: CGPoint(x: geometry.planeRect.minX, y: geometry.planeRect.minY)) == .plane, "plane corner")
    check(geometry.region(at: CGPoint(x: center.x, y: center.y + mid)) == .ring, "ring")
    check(geometry.region(at: CGPoint(x: 0, y: 0)) == .ring && geometry.region(at: CGPoint(x: -50, y: 400)) == .ring,
          "outside the ring is the ring")
    check(geometry.region(at: CGPoint(x: center.x, y: geometry.planeRect.maxY + 3)) == .plane, "just above the plane")
    check(geometry.region(at: CGPoint(x: center.x, y: center.y + geometry.innerRadius - 3)) == .ring,
          "just inside the ring")

    // Tone mapping is clamped to the plane and inverts point(saturation:brightness:).
    let plane = geometry.planeRect
    let tones: [(CGPoint, Double, Double)] = [
        (CGPoint(x: plane.minX, y: plane.minY), 0, 0), (CGPoint(x: plane.maxX, y: plane.maxY), 1, 1),
        (CGPoint(x: plane.midX, y: plane.minY + plane.height / 4), 0.5, 0.25),
        (CGPoint(x: -1000, y: 5000), 0, 1), (CGPoint(x: 5000, y: -1000), 1, 0)
    ]
    for (point, saturation, brightness) in tones {
        let tone = geometry.tone(at: point)
        check(near(tone.saturation, saturation) && near(tone.brightness, brightness), "tone at \(point): \(tone)")
    }
    let placed = geometry.point(saturation: 0.3, brightness: 0.9)
    let tone = geometry.tone(at: placed)
    check(near(tone.saturation, 0.3, 1e-12) && near(tone.brightness, 0.9, 1e-12), "tone round trip")
}

@MainActor
private func checkDrags() {
    let geometry = PanelColorWheelGeometry(side: 280)
    let center = geometry.center
    let mid = geometry.ringMidRadius
    let current = PanelHSB(hue: 100, saturation: 0.4, brightness: 0.7)

    // Grabbing the hue handle off its center does not move it; moving the pointer turns it.
    let handle = geometry.point(hue: 100, radius: mid)
    let grab = CGPoint(x: handle.x + 6, y: handle.y + 5)
    let hueDrag = PanelColorWheelDrag.begin(at: grab, in: geometry, current: current)
    let grabbed = hueDrag.position(at: grab, in: geometry, current: current)
    check(grabbed.map { near($0, hue: 100, saturation: 0.4, brightness: 0.7, 1e-9) } == true,
          "grabbing the hue handle keeps the hue: \(String(describing: grabbed))")
    let pointerHue = geometry.hue(at: grab)!
    let turned = hueDrag.position(at: geometry.point(hue: pointerHue + 30, radius: geometry.distanceFromCenter(grab)),
                                  in: geometry, current: current)
    check(turned.map { near($0.hue, 130, 1e-9) && $0.saturation == 0.4 } == true, "turning by 30 degrees: \(String(describing: turned))")

    // A press elsewhere on the ring moves the hue there, and the drag wraps through red.
    let press = geometry.point(hue: 350, radius: mid)
    let jump = PanelColorWheelDrag.begin(at: press, in: geometry, current: current)
    check(jump == .hue(offset: 0), "a press on the ring away from the handle has no offset")
    check(jump.position(at: press, in: geometry, current: current).map { near($0.hue, 350, 1e-9) } == true, "press sets hue")
    let wrapped = jump.position(at: geometry.point(hue: 10, radius: mid), in: geometry, current: current)
    check(wrapped.map { near($0.hue, 10, 1e-9) } == true, "dragging through red wraps: \(String(describing: wrapped))")
    check(jump.position(at: center, in: geometry, current: current) == nil, "the center keeps the hue")
    let far = jump.position(at: CGPoint(x: center.x + 2000, y: center.y), in: geometry, current: current)
    check(far.map { near($0.hue, 90, 1e-9) } == true, "a hue drag far outside the wheel still follows the angle")

    // Grabbing the tone handle off its center does not move it; a drag past the edge clamps.
    let toneHandle = geometry.point(saturation: 0.4, brightness: 0.7)
    let toneGrab = CGPoint(x: toneHandle.x - 4, y: toneHandle.y + 3)
    let toneDrag = PanelColorWheelDrag.begin(at: toneGrab, in: geometry, current: current)
    let toneGrabbed = toneDrag.position(at: toneGrab, in: geometry, current: current)
    check(toneGrabbed.map { near($0, hue: 100, saturation: 0.4, brightness: 0.7, 1e-9) } == true,
          "grabbing the tone handle keeps the tone: \(String(describing: toneGrabbed))")
    let clampedTone = toneDrag.position(at: CGPoint(x: 2000, y: -2000), in: geometry, current: current)
    check(clampedTone.map { $0.saturation == 1 && $0.brightness == 0 && $0.hue == 100 } == true, "a tone drag clamps")
    let tonePress = PanelColorWheelDrag.begin(at: center, in: geometry, current: current)
    check(tonePress == .tone(dx: 0, dy: 0), "a press in the plane away from the handle has no offset")
    check(tonePress.position(at: center, in: geometry, current: current).map {
        near($0.saturation, 0.5, 1e-9) && near($0.brightness, 0.5, 1e-9) } == true, "a press sets the tone")

    // A tone handle at the plane's edge can be grabbed from just outside the plane.
    let edge = PanelHSB(hue: 0, saturation: 1, brightness: 1)
    let edgePoint = geometry.point(saturation: 1, brightness: 1)
    let edgeDrag = PanelColorWheelDrag.begin(at: CGPoint(x: edgePoint.x + 4, y: edgePoint.y + 4), in: geometry, current: edge)
    check(edgeDrag == .tone(dx: -4, dy: -4), "an edge handle is grabbed, not the ring: \(edgeDrag)")
}

@MainActor
private func checkWheelDraft() throws {
    let initial = try PanelRGBColor(red: 12.5, green: 200.25, blue: 85.0 / 3)
    var draft = PanelColorDraft(initial: initial)
    let expected = PanelHSB(initial)
    check(draft.hsb == expected && !draft.isChanged, "the wheel starts at the initial color")
    check(draft.texts[.hue] == PanelColorDraft.hueText(expected.hue) && draft.texts[.saturation] == "94"
          && draft.texts[.brightness] == "79", "initial HSB texts: \(draft.texts)")
    // Displayed HSB is rounded, but an untouched color stays exact through a reconcile.
    draft.reconcile(draft.texts)
    check(draft.color == initial, "unchanged HSB texts keep the exact color")

    draft.moveHue(to: 240)
    check(draft.hsb.hue == 240 && near(draft.hsb.saturation, expected.saturation) && draft.isChanged, "hue moved")
    let color = draft.color
    check(color == PanelHSB(hue: 240, saturation: expected.saturation, brightness: expected.brightness).color.wholeChannels,
          "the wheel color is whole channels: \(color)")
    check(draft.texts[.hue] == "240" && draft.texts[.saturation] == "94" && draft.texts[.hex] == color.hex
          && draft.texts[.red] == PanelColorDraft.text(for: color.red), "hue texts: \(draft.texts)")
    draft.moveHue(to: 600)
    check(draft.hsb.hue == 240, "a hue of 600 wraps to 240")
    draft.moveHue(to: .nan)
    check(draft.hsb.hue == 240, "a non-finite hue is ignored")

    // The position is kept exactly, not re-derived from rounded channels, so handles never jump.
    draft.moveTone(saturation: 0.333, brightness: 0.777)
    check(draft.hsb == PanelHSB(hue: 240, saturation: 0.333, brightness: 0.777), "tone kept exactly: \(draft.hsb)")
    check(draft.texts[.saturation] == "33" && draft.texts[.brightness] == "78", "tone texts")

    // A gray keeps the hue, so saturation returns along the same hue.
    draft.edit(.hex, text: "808080")
    check(draft.hsb.hue == 240 && draft.hsb.saturation == 0 && draft.texts[.hue] == "240", "gray keeps hue")
    draft.moveTone(saturation: 1, brightness: draft.hsb.brightness)
    check(draft.color.blue > draft.color.red && draft.color.red == draft.color.green, "saturating gray returns to blue")
    // Black keeps hue and saturation.
    draft.edit(.brightness, text: "0")
    check(draft.color == (try PanelRGBColor(red: 0, green: 0, blue: 0)) && draft.hsb.saturation == 1, "black")
    draft.edit(.brightness, text: "100")
    check(draft.color == (try PanelRGBColor(red: 0, green: 0, blue: 255)), "brightening black restores the hue")

    // HSB entry: strict, refused not clamped, and hue 360 is red.
    draft.edit(.hue, text: "360")
    check(draft.color == (try PanelRGBColor(red: 255, green: 0, blue: 0)) && draft.texts[.hue] == "360", "hue 360")
    let before = draft.color
    for (field, text, message) in [(PanelColorDraft.Field.hue, "361", PanelColorDraft.hueRangeMessage),
                                   (.saturation, "100.5", PanelColorDraft.percentRangeMessage),
                                   (.brightness, "-1", PanelColorDraft.channelSyntaxMessage),
                                   (.saturation, "", PanelColorDraft.percentRangeMessage),
                                   (.hue, "1e2", PanelColorDraft.channelSyntaxMessage)] {
        draft.edit(field, text: text)
        check(draft.color == before && draft.errors[field] == message, "\(field.name) \"\(text)\" refused: \(String(describing: draft.errors[field]))")
    }
    check(draft.firstError?.field == .hue, "the hue error is first")
    draft.edit(.hue, text: "120.5")
    draft.edit(.saturation, text: "50")
    draft.edit(.brightness, text: "100")
    check(draft.hsb == PanelHSB(hue: 120.5, saturation: 0.5, brightness: 1) && draft.isValid,
          "decimal HSB entries are kept: \(draft.hsb) \(draft.errors)")
    check(draft.color == PanelHSB(hue: 120.5, saturation: 0.5, brightness: 1).color.wholeChannels, "HSB color")

    // An RGB edit with an invalid HSB field replaces that field's text and clears its error.
    draft.edit(.saturation, text: "abc")
    draft.edit(.red, text: "10")
    check(draft.errors[.saturation] == nil && draft.texts[.saturation] == PanelColorDraft.percentText(draft.hsb.saturation),
          "RGB entry rewrites HSB")

    // A silent HSB edit wins over the unchanged RGB display.
    var silent = PanelColorDraft(initial: initial)
    var display = silent.texts
    display[.hue] = "0"
    silent.reconcile(display)
    check(silent.hsb.hue == 0 && silent.texts[.hue] == "0" && silent.color.red > silent.color.green,
          "a silent hue edit was reverted by the RGB display: \(silent.color)")

    // An invalid entry alone counts as a change, so Reset can clear it.
    var typed = PanelColorDraft(initial: initial)
    typed.edit(.red, text: "x")
    check(typed.isChanged && typed.color == initial, "an invalid entry is a change")

    // Reset returns the exact fractional color and clears errors.
    draft.edit(.green, text: "999")
    draft.reset()
    check(draft.color == initial && draft.hsb == expected && draft.isValid && !draft.isChanged
          && draft.texts == PanelColorDraft(initial: initial).texts, "reset")
}

@MainActor
private func checkSessions() async throws {
    let request = try PanelColorPickerRequest(id: 1, initial: PanelRGBColor(red: 10, green: 20, blue: 30))
    let picker = PanelColorPicker()

    // Confirm, then a late cancel and a second finish change nothing.
    let presenter = FakePresenter()
    async let confirmed = picker.choose(request, presenter: presenter)
    await waitUntil { presenter.finish != nil }
    check(picker.isPresenting && presenter.presented == [request.initial], "presented once with the initial color")
    let second = await picker.choose(request, presenter: FakePresenter())
    check((try? second.get()) == nil, "a second picker is refused while one is open")
    presenter.finish?(.confirmed(NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)))
    presenter.finish?(.cancelled)
    picker.cancel()
    let outcome = try await confirmed.get()
    let orange = try PanelRGBColor(red: 255, green: 127.5, blue: 0)
    check(outcome == .chosen(orange), "chosen color: \(outcome)")
    check(presenter.dismissals == 1 && !picker.isPresenting, "dismissed exactly once")

    // The sheet reports exact channels, which are returned as they are, once.
    let exact = FakePresenter()
    let fractional = try PanelRGBColor(red: 12.5, green: 200.25, blue: 85.0 / 3)
    async let exactChoice = picker.choose(request, presenter: exact)
    await waitUntil { exact.finish != nil }
    exact.finish?(.chosen(fractional))
    exact.finish?(.chosen(try PanelRGBColor(red: 1, green: 2, blue: 3)))
    exact.finish?(.cancelled)
    check(try await exactChoice.get() == .chosen(fractional) && exact.dismissals == 1, "exact chosen channels")

    // A host cancel wins over a later chosen color.
    let lateChoice = FakePresenter()
    async let cancelledFirst = picker.choose(request, presenter: lateChoice)
    await waitUntil { lateChoice.finish != nil }
    picker.cancel()
    lateChoice.finish?(.chosen(fractional))
    check(try await cancelledFirst.get() == .cancelled && lateChoice.dismissals == 1, "cancel before chosen")

    // User cancel.
    let cancelling = FakePresenter()
    async let cancelled = picker.choose(request, presenter: cancelling)
    await waitUntil { cancelling.finish != nil }
    cancelling.finish?(.cancelled)
    check(try await cancelled.get() == .cancelled && cancelling.dismissals == 1, "user cancel")

    // Panel close or navigation: the host calls cancel().
    let closing = FakePresenter()
    async let closed = picker.choose(request, presenter: closing)
    await waitUntil { closing.finish != nil }
    picker.cancel()
    closing.finish?(.confirmed(.red))
    check(try await closed.get() == .cancelled && closing.dismissals == 1, "host cancel wins once")

    // A presenter that cannot show anything reports why, and the picker is free again.
    let refusing = FakePresenter()
    refusing.failure = PanelColorPickerError("Close the open dialog, then choose the color again.")
    let refused = await picker.choose(request, presenter: refusing)
    if case .failure(let error) = refused {
        check(error.localizedDescription == "Close the open dialog, then choose the color again.", "presenter error is reported")
    } else { check(false, "presenter error is reported") }
    check(!picker.isPresenting && refusing.dismissals == 1, "a failed presentation leaves nothing shown")

    // A confirmed color that has no RGB form is an error, not a color.
    let patterned = FakePresenter()
    async let unrepresentable = picker.choose(request, presenter: patterned)
    await waitUntil { patterned.finish != nil }
    patterned.finish?(.confirmed(NSColor(patternImage: NSImage(size: NSSize(width: 1, height: 1)))))
    check((try? await unrepresentable.get()) == nil && patterned.dismissals == 1, "unrepresentable color fails")

    // Task cancellation cancels the choice.
    let cancellable = FakePresenter()
    let task = Task { @MainActor in await picker.choose(request, presenter: cancellable) }
    await waitUntil { cancellable.finish != nil }
    task.cancel()
    check(try await task.value.get() == .cancelled && cancellable.dismissals == 1, "task cancellation")

    // A cancellation handler queued by an ended task must not cancel the next choice.
    let oldPresenter = FakePresenter()
    let oldTask = Task { @MainActor in await picker.choose(request, presenter: oldPresenter) }
    await waitUntil { oldPresenter.finish != nil }
    oldPresenter.finish?(.confirmed(.red))
    oldTask.cancel()
    let nextPresenter = FakePresenter()
    let confirmNext = Task { @MainActor in
        await waitUntil { nextPresenter.finish != nil }
        nextPresenter.finish?(.confirmed(.green))
    }
    let nextChoice = await picker.choose(request, presenter: nextPresenter)
    await confirmNext.value
    check(try nextChoice.get() == .chosen(PanelRGBColor(converting: .green)),
          "a late cancellation from the old task cancelled the next choice")
    check(try await oldTask.value.get() == .chosen(PanelRGBColor(converting: .red)),
          "the already confirmed choice changed after cancellation")

    // An already cancelled task shows nothing.
    let never = FakePresenter()
    let precancelled = Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        return await picker.choose(request, presenter: never)
    }
    check(try await precancelled.value.get() == .cancelled && never.presented.isEmpty, "pre-cancelled task")
    check(!picker.isPresenting, "idle at the end")
}

@main
struct PanelColorPickerLogic {
    @MainActor
    static func main() async {
        do {
            try checkRequests()
            try checkConversion()
            try checkEntry()
            try checkDraft()
            try checkHSB()
            checkGeometry()
            checkDrags()
            try checkWheelDraft()
            try await checkSessions()
        } catch {
            failures += 1
            print("FAIL: \(error)")
        }
        if failures > 0 {
            print("\(failures) color picker check(s) failed")
            exit(1)
        }
        print("PanelColorPickerLogic: all checks passed")
    }
}
