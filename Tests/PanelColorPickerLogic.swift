// Headless checks for Sources/PanelColorPicker.swift: request validation, color conversion, strict
// channel and hexadecimal entry, the sheet's draft model, and the resolve-once session logic with a
// fake presenter. It creates no window, panel or sheet and sends no input. The sheet itself needs a
// separate desktop-session fixture.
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
    draft.slide(.blue, to: 99.6)
    check(draft.isValid && draft.color.blue == 100 && draft.texts[.blue] == "100" && draft.texts[.hex] == "FF8064",
          "a slider sets a whole channel and clears its error")
    draft.slide(.red, to: 255)
    check(draft.color.red == 255 && draft.texts[.red] == "255", "a slider at the current value changes nothing")
    draft.slide(.green, to: .nan)
    check(draft.color.green == 128, "a non-finite slider value is ignored")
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
