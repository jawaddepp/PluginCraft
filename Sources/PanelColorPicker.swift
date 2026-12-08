import AppKit

// Interactive color choice for the ActionJSON `showColorPicker` command.
//
// PluginCraft supports one explicit subset of that command, defined from the public batchPlay
// documentation and the input shape a panel sends: an RGB color whose red, green and blue channels
// are numbers from 0 to 255 in sRGB. The panel runtime (PanelRuntime/color-picker.js) validates the
// descriptor and sends `colorPicker` with `{id, red, green, blue}`; this file validates that request
// again, shows an own RGB chooser sheet on the panel's host window, and replies once with
// `{id, state: "chosen", red, green, blue}` or `{id, state: "cancelled"}`.
//
// No alpha, CMYK, Lab or other color models are accepted or returned, and choosing a color never
// changes a document, its history, or the editor's foreground or background colors.
//
// The sheet is self-contained: sliders, numeric and hexadecimal text fields, a preview, and OK and
// Cancel. It uses no shared Colors window (NSColorPanel), so no process-wide chooser, target or
// action is read or changed. An untouched channel is returned exactly as requested, fractions
// included; typed values are parsed strictly and refused, never clamped, when invalid.
//
// Public Apple API used: NSWindow sheets (`beginSheet(_:completionHandler:)`, `endSheet(_:)`),
// NSSlider, NSTextField with NSTextFieldDelegate, NSGridView, NSStackView and NSAccessibility.

/// A color as sRGB channels from 0 to 255. Fractional channels are kept as they are.
struct PanelRGBColor: Sendable, Equatable {
    static let channelRange: ClosedRange<Double> = 0...255

    let red: Double
    let green: Double
    let blue: Double

    init(red: Double, green: Double, blue: Double) throws {
        for (name, value) in [("red", red), ("green", green), ("blue", blue)] {
            guard value.isFinite, Self.channelRange.contains(value) else {
                throw PanelColorPickerError("The color's \(name) value must be a number from 0 to 255.")
            }
        }
        // -0 is a valid JSON number that compares equal to 0; report it as 0.
        self.red = red == 0 ? 0 : red
        self.green = green == 0 ? 0 : green
        self.blue = blue == 0 ? 0 : blue
    }

    /// Reads one channel from a WebKit message value. WebKit delivers JavaScript numbers as
    /// NSNumber and JavaScript booleans as NSNumber backed by CFBoolean, which is refused here.
    static func channel(_ value: Any?, named name: String) throws -> Double {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw PanelColorPickerError("The color's \(name) value must be a number from 0 to 255.")
        }
        return number.doubleValue
    }

    /// Converts an AppKit color to sRGB. A wide-gamut choice is mapped into
    /// sRGB by AppKit's color conversion; any remaining rounding outside 0...1 is clamped.
    init(converting color: NSColor) throws {
        guard let srgb = color.usingColorSpace(.sRGB) else {
            throw PanelColorPickerError("The chosen color cannot be represented in RGB.")
        }
        let components = [srgb.redComponent, srgb.greenComponent, srgb.blueComponent].map(Double.init)
        guard components.allSatisfy(\.isFinite) else {
            throw PanelColorPickerError("The chosen color cannot be represented in RGB.")
        }
        let scaled = components.map { min(max($0, 0), 1) * 255 }
        try self.init(red: scaled[0], green: scaled[1], blue: scaled[2])
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
    }

    /// A short readout such as "Red 12, Green 34.5, Blue 255", for the sheet and VoiceOver.
    var spokenDescription: String {
        "Red \(Self.format(red)), Green \(Self.format(green)), Blue \(Self.format(blue))"
    }

    static func format(_ channel: Double) -> String {
        let rounded = (channel * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }
}

struct PanelColorPickerError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let busy = PanelColorPickerError("A color picker is already open for this panel.")
}

/// The host request `colorPicker`. Its fields are exactly `id`, `red`, `green` and `blue`.
struct PanelColorPickerRequest: Sendable, Equatable {
    static let operation = "colorPicker"
    static let fields: Set<String> = ["id", "red", "green", "blue"]
    static let maximumID = Int(Int32.max)

    let id: Int
    let initial: PanelRGBColor

    init(id: Int, initial: PanelRGBColor) throws {
        guard (1...Self.maximumID).contains(id) else { throw PanelColorPickerError("The color picker request is invalid.") }
        self.id = id
        self.initial = initial
    }

    init(_ parameters: [String: Any]) throws {
        guard Set(parameters.keys) == Self.fields else { throw PanelColorPickerError("The color picker request is invalid.") }
        guard let number = parameters["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let id = Int(exactly: number.doubleValue) else {
            throw PanelColorPickerError("The color picker request is invalid.")
        }
        let initial = try PanelRGBColor(red: PanelRGBColor.channel(parameters["red"], named: "red"),
                                        green: PanelRGBColor.channel(parameters["green"], named: "green"),
                                        blue: PanelRGBColor.channel(parameters["blue"], named: "blue"))
        try self.init(id: id, initial: initial)
    }
}

enum PanelColorPickerOutcome: Sendable, Equatable {
    case chosen(PanelRGBColor)
    case cancelled

    /// The reply the panel runtime expects for request `id`.
    func reply(id: Int) -> [String: Any] {
        switch self {
        case .chosen(let color): ["id": id, "state": "chosen", "red": color.red, "green": color.green, "blue": color.blue]
        case .cancelled: ["id": id, "state": "cancelled"]
        }
    }
}

/// How a presentation ended. `chosen` carries the exact channels the user confirmed; `confirmed`
/// carries an AppKit color that is converted to sRGB first.
enum PanelColorPresentationEnd {
    case chosen(PanelRGBColor)
    case confirmed(NSColor)
    case cancelled
}

/// Shows a color chooser. `present` either throws, having shown nothing, or shows the chooser and
/// later calls `finish` at most once. `dismiss` removes everything the presentation showed or
/// changed, is idempotent, and never calls `finish`.
@MainActor
protocol PanelColorPresenting: AnyObject {
    func present(initial: PanelRGBColor, finish: @escaping @MainActor (PanelColorPresentationEnd) -> Void) throws
    func dismiss()
}

/// One color choice at a time for a panel window. Every `choose` resolves exactly once: with the
/// chosen color, with `cancelled` (Cancel, Escape, `cancel()`, Task cancellation, or the host window
/// closing), or with an error that says why no chooser could be shown.
@MainActor
final class PanelColorPicker {
    private final class Session {
        let id: UUID
        let presenter: any PanelColorPresenting
        var continuation: CheckedContinuation<Result<PanelColorPickerOutcome, any Error>, Never>?

        init(id: UUID, presenter: any PanelColorPresenting,
             continuation: CheckedContinuation<Result<PanelColorPickerOutcome, any Error>, Never>) {
            self.id = id
            self.presenter = presenter
            self.continuation = continuation
        }
    }

    private var active: Session?

    init() {}

    var isPresenting: Bool { active != nil }

    /// Shows the RGB chooser sheet on `window`, which must be the window that hosts the requesting
    /// panel.
    func choose(_ request: PanelColorPickerRequest, attachedTo window: NSWindow,
                title: String) async -> Result<PanelColorPickerOutcome, any Error> {
        if active != nil { return .failure(PanelColorPickerError.busy) }
        return await choose(request, presenter: PanelColorSheet(hostWindow: window, title: title))
    }

    func choose(_ request: PanelColorPickerRequest,
                presenter: any PanelColorPresenting) async -> Result<PanelColorPickerOutcome, any Error> {
        if active != nil { return .failure(PanelColorPickerError.busy) }
        if Task.isCancelled { return .success(.cancelled) }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                begin(id, presenter, initial: request.initial, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let active = self.active, active.id == id else { return }
                self.resolve(active, .success(.cancelled))
            }
        }
    }

    /// Ends the current choice, if any, as cancelled and removes its chooser at once.
    func cancel() {
        if let active { resolve(active, .success(.cancelled)) }
    }

    private func begin(_ id: UUID, _ presenter: any PanelColorPresenting, initial: PanelRGBColor,
                       continuation: CheckedContinuation<Result<PanelColorPickerOutcome, any Error>, Never>) {
        guard active == nil else {
            continuation.resume(returning: .failure(PanelColorPickerError.busy))
            return
        }
        let session = Session(id: id, presenter: presenter, continuation: continuation)
        active = session
        do {
            try presenter.present(initial: initial) { [weak self, weak session] end in
                guard let self, let session else { return }
                self.finish(session, end)
            }
        } catch {
            resolve(session, .failure(error))
        }
    }

    private func finish(_ session: Session, _ end: PanelColorPresentationEnd) {
        switch end {
        case .cancelled:
            resolve(session, .success(.cancelled))
        case .chosen(let color):
            resolve(session, .success(.chosen(color)))
        case .confirmed(let color):
            resolve(session, Result { .chosen(try PanelRGBColor(converting: color)) })
        }
    }

    private func resolve(_ session: Session, _ result: Result<PanelColorPickerOutcome, any Error>) {
        guard active === session, let continuation = session.continuation else { return }
        session.continuation = nil
        active = nil
        session.presenter.dismiss()
        continuation.resume(returning: result)
    }
}

/// What the sheet's fields and sliders hold. It changes `color` only for a valid entry and never
/// clamps or rounds what the user typed; an untouched channel keeps its exact initial value.
struct PanelColorDraft: Equatable {
    enum Field: CaseIterable, Sendable {
        case red, green, blue, hex

        var name: String {
            switch self {
            case .red: "Red"
            case .green: "Green"
            case .blue: "Blue"
            case .hex: "Hex"
            }
        }

        static let channels: [Field] = [.red, .green, .blue]
    }

    static let emptyChannelMessage = "Enter a value from 0 to 255."
    static let channelSyntaxMessage = "Use digits, with a period for decimals, such as 128 or 12.5."
    static let channelRangeMessage = "Enter a value from 0 to 255."
    static let hexMessage = "Enter six hexadecimal digits, such as 1A2B3C."

    private(set) var color: PanelRGBColor
    private(set) var texts: [Field: String]
    private(set) var errors: [Field: String] = [:]

    init(initial: PanelRGBColor) {
        color = initial
        texts = [.hex: initial.hex]
        for field in Field.channels { texts[field] = Self.text(for: initial.value(field)) }
    }

    var isValid: Bool { errors.isEmpty }

    /// Reconcile edits which did not send a text-change notification. Determine them before
    /// updating dependent fields, so an unchanged old hex display cannot undo a new channel.
    mutating func reconcile(_ displayed: [Field: String]) {
        let edited = Field.allCases.compactMap { field -> (Field, String)? in
            guard let text = displayed[field], text != texts[field] else { return nil }
            return (field, text)
        }
        for (field, text) in edited { edit(field, text: text) }
    }

    /// The first invalid field in display order, with its message.
    var firstError: (field: Field, message: String)? {
        for field in Field.allCases { if let message = errors[field] { return (field, message) } }
        return nil
    }

    /// Applies text the user typed into `field`. Unchanged text changes nothing.
    mutating func edit(_ field: Field, text: String) {
        guard texts[field] != text else { return }
        texts[field] = text
        do {
            if field == .hex {
                color = try Self.parseHex(text)
                for channel in Field.channels {
                    texts[channel] = Self.text(for: color.value(channel))
                    errors[channel] = nil
                }
            } else {
                color = try color.replacing(field, with: Self.parseChannel(text))
                texts[.hex] = color.hex
                errors[.hex] = nil
            }
            errors[field] = nil
        } catch let error as PanelColorPickerError {
            errors[field] = error.message
        } catch {
            errors[field] = field == .hex ? Self.hexMessage : Self.channelRangeMessage
        }
    }

    /// Applies a slider position for a channel, as a whole number from 0 to 255.
    mutating func slide(_ field: Field, to value: Double) {
        guard field != .hex, value.isFinite, value != color.value(field),
              let updated = try? color.replacing(field, with: value.rounded()) else { return }
        color = updated
        texts[field] = Self.text(for: updated.value(field))
        texts[.hex] = updated.hex
        errors[field] = nil
        errors[.hex] = nil
    }

    /// A channel's field text: whole numbers as they are, fractions to at most four decimals. The
    /// text is only a display; the exact value is kept until the user edits it.
    static func text(for channel: Double) -> String {
        if channel == channel.rounded() { return String(Int(channel)) }
        var text = String(format: "%.4f", channel)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// Reads a channel typed as plain decimal digits with at most one period (surrounding spaces are
    /// ignored). Signs, exponents, grouping and values outside 0...255 are refused, not clamped.
    static func parseChannel(_ text: String) throws(PanelColorPickerError) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw PanelColorPickerError(emptyChannelMessage) }
        var digits = 0
        var periods = 0
        for byte in trimmed.utf8 {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digits += 1
            case UInt8(ascii: "."): periods += 1
            default: throw PanelColorPickerError(channelSyntaxMessage)
            }
        }
        guard digits > 0, periods <= 1, let value = Double(trimmed) else {
            throw PanelColorPickerError(channelSyntaxMessage)
        }
        guard value.isFinite, PanelRGBColor.channelRange.contains(value) else {
            throw PanelColorPickerError(channelRangeMessage)
        }
        return value
    }

    /// Reads exactly six hexadecimal digits, optionally after one "#" (surrounding spaces are ignored).
    static func parseHex(_ text: String) throws(PanelColorPickerError) -> PanelRGBColor {
        var trimmed = Substring(text.trimmingCharacters(in: .whitespaces))
        if trimmed.hasPrefix("#") { trimmed.removeFirst() }
        let bytes = Array(trimmed.utf8)
        var values: [Double] = []
        guard bytes.count == 6 else { throw PanelColorPickerError(hexMessage) }
        for index in stride(from: 0, to: 6, by: 2) {
            guard let high = hexDigit(bytes[index]), let low = hexDigit(bytes[index + 1]) else {
                throw PanelColorPickerError(hexMessage)
            }
            values.append(Double(high * 16 + low))
        }
        do { return try PanelRGBColor(red: values[0], green: values[1], blue: values[2]) }
        catch { throw PanelColorPickerError(hexMessage) }
    }

    private static func hexDigit(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte - UInt8(ascii: "A")) + 10
        default: nil
        }
    }
}

extension PanelRGBColor {
    /// Six uppercase hexadecimal digits of the channels rounded to whole numbers.
    var hex: String {
        String(format: "%02X%02X%02X", Int(red.rounded()), Int(green.rounded()), Int(blue.rounded()))
    }

    func value(_ field: PanelColorDraft.Field) -> Double {
        switch field {
        case .red: red
        case .green: green
        case .blue, .hex: blue
        }
    }

    func replacing(_ field: PanelColorDraft.Field, with value: Double) throws -> PanelRGBColor {
        switch field {
        case .red: try PanelRGBColor(red: value, green: green, blue: blue)
        case .green: try PanelRGBColor(red: red, green: value, blue: blue)
        case .blue, .hex: try PanelRGBColor(red: red, green: green, blue: value)
        }
    }
}

/// An own RGB chooser sheet on the panel's host window: red, green and blue sliders with numeric
/// fields, a hexadecimal field, a preview, and OK and Cancel. It uses no shared panel and no
/// process-wide target, and it changes nothing outside the sheet.
@MainActor
final class PanelColorSheet: NSObject, PanelColorPresenting, NSTextFieldDelegate {
    private weak var hostWindow: NSWindow?
    private let title: String
    private var draft: PanelColorDraft?
    private var sheet: NSPanel?
    private var swatch: PanelColorSwatch?
    private var readout: NSTextField?
    private var feedback: NSTextField?
    private var fields: [PanelColorDraft.Field: NSTextField] = [:]
    private var sliders: [PanelColorDraft.Field: NSSlider] = [:]
    private var controls: [NSControl] = []
    private var announcedError: String?
    private var finish: (@MainActor (PanelColorPresentationEnd) -> Void)?

    private static let helpText = "Red, green and blue are from 0 to 255. Decimals are kept."

    init(hostWindow: NSWindow, title: String) {
        self.hostWindow = hostWindow
        self.title = title
    }

    func present(initial: PanelRGBColor, finish: @escaping @MainActor (PanelColorPresentationEnd) -> Void) throws {
        guard sheet == nil, self.finish == nil else { throw PanelColorPickerError.busy }
        guard let host = hostWindow, host.isVisible else {
            throw PanelColorPickerError("The panel's window is not available for a color choice.")
        }
        guard host.attachedSheet == nil else {
            throw PanelColorPickerError("Close the open dialog, then choose the color again.")
        }
        draft = PanelColorDraft(initial: initial)
        let sheet = makeSheet(initial: initial)
        self.sheet = sheet
        self.finish = finish
        render()
        NotificationCenter.default.addObserver(self, selector: #selector(hostWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: host)
        host.beginSheet(sheet, completionHandler: nil)
        if let red = fields[.red] { sheet.makeFirstResponder(red) }
    }

    func dismiss() {
        finish = nil
        NotificationCenter.default.removeObserver(self)
        for control in controls {
            control.target = nil
            control.action = nil
            (control as? NSTextField)?.delegate = nil
        }
        controls = []
        fields = [:]
        sliders = [:]
        if let sheet {
            self.sheet = nil
            sheet.makeFirstResponder(nil)
            if let parent = sheet.sheetParent { parent.endSheet(sheet) }
            sheet.orderOut(nil)
        }
        swatch = nil
        readout = nil
        feedback = nil
        draft = nil
        announcedError = nil
    }

    private func end(_ outcome: PanelColorPresentationEnd) {
        guard let finish else { return }
        self.finish = nil
        finish(outcome)
    }

    @objc private func confirm(_ sender: Any?) {
        guard finish != nil, let sheet else { return }
        // Take what each field shows now, so an edit no change notification reported still counts.
        draft?.reconcile(fields.mapValues { $0.stringValue })
        render()
        guard let draft else { return }
        if let invalid = draft.firstError {
            if let control = fields[invalid.field] { sheet.makeFirstResponder(control) }
            announce("\(invalid.field.name): \(invalid.message)")
            return
        }
        end(.chosen(draft.color))
    }

    @objc private func cancelChoice(_ sender: Any?) { end(.cancelled) }

    @objc private func hostWillClose(_ notification: Notification) { end(.cancelled) }

    @objc private func sliderMoved(_ sender: NSSlider) {
        guard let field = sliders.first(where: { $0.value === sender })?.key else { return }
        draft?.slide(field, to: sender.doubleValue)
        render()
    }

    func controlTextDidChange(_ notification: Notification) { fieldEdited(notification) }

    func controlTextDidEndEditing(_ notification: Notification) { fieldEdited(notification) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            confirm(control)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            cancelChoice(control)
            return true
        default:
            return false
        }
    }

    private func fieldEdited(_ notification: Notification) {
        guard let control = notification.object as? NSTextField,
              let field = fields.first(where: { $0.value === control })?.key else { return }
        draft?.edit(field, text: control.stringValue)
        render()
    }

    /// Shows the draft in every control. A field's text is replaced only when it differs, so the
    /// field the user is typing in keeps its text and insertion point.
    private func render() {
        guard let draft else { return }
        for (field, control) in fields {
            let text = draft.texts[field] ?? ""
            if control.stringValue != text { control.stringValue = text }
            let error = draft.errors[field]
            control.textColor = error == nil ? .controlTextColor : .systemRed
            control.setAccessibilityHelp(error)
        }
        for (field, slider) in sliders {
            let value = draft.color.value(field)
            if slider.doubleValue != value { slider.doubleValue = value }
        }
        swatch?.color = draft.color.nsColor
        swatch?.setAccessibilityValueDescription(draft.color.spokenDescription)
        readout?.stringValue = draft.color.spokenDescription
        if let invalid = draft.firstError {
            let others = draft.errors.count - 1
            let message = "\(invalid.field.name): \(invalid.message)" + (others > 0 ? " (\(others) more)" : "")
            feedback?.stringValue = message
            feedback?.textColor = .systemRed
            if announcedError != message { announce(message) }
            announcedError = message
        } else {
            feedback?.stringValue = Self.helpText
            feedback?.textColor = .secondaryLabelColor
            announcedError = nil
        }
    }

    private func announce(_ message: String) {
        guard let feedback else { return }
        NSAccessibility.post(element: feedback, notification: .announcementRequested,
                             userInfo: [.announcement: message,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func makeSheet(initial: PanelRGBColor) -> NSPanel {
        let width: CGFloat = 420
        let inset: CGFloat = 20
        let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: 280), styleMask: [.titled],
                            backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.title = "Choose a Color"
        sheet.setAccessibilityTitle("Choose a Color")
        sheet.autorecalculatesKeyViewLoop = true

        let heading = NSTextField(labelWithString: "Choose a Color")
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let message = NSTextField(wrappingLabelWithString:
            "\(title) asks for a color. Set red, green and blue, or a hexadecimal value, then click OK.")
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.preferredMaxLayoutWidth = width - 2 * inset

        let swatch = PanelColorSwatch(color: initial.nsColor)
        swatch.setAccessibilityLabel("Chosen color")
        swatch.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            swatch.widthAnchor.constraint(equalToConstant: 56),
            swatch.heightAnchor.constraint(equalToConstant: 32)
        ])
        let readout = NSTextField(labelWithString: initial.spokenDescription)
        readout.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        readout.setAccessibilityElement(false)
        let colorRow = NSStackView(views: [swatch, readout])
        colorRow.orientation = .horizontal
        colorRow.spacing = 10

        var rows: [[NSView]] = []
        for field in PanelColorDraft.Field.channels {
            let label = NSTextField(labelWithString: "\(field.name):")
            let slider = NSSlider(value: initial.value(field), minValue: 0, maxValue: 255,
                                  target: self, action: #selector(sliderMoved(_:)))
            slider.isContinuous = true
            slider.setAccessibilityLabel(field.name)
            slider.translatesAutoresizingMaskIntoConstraints = false
            slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
            let entry = makeField(width: 72, accessibilityLabel: "\(field.name) value, 0 to 255")
            sliders[field] = slider
            fields[field] = entry
            controls += [slider, entry]
            rows.append([label, slider, entry])
        }
        let hexLabel = NSTextField(labelWithString: "Hex:")
        let hexField = makeField(width: 88, accessibilityLabel: "Hexadecimal color, six digits")
        hexField.placeholderString = "RRGGBB"
        hexField.alignment = .left
        fields[.hex] = hexField
        controls.append(hexField)
        rows.append([hexLabel, hexField, NSGridCell.emptyContentView])

        let grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.column(at: 2).xPlacement = .trailing
        grid.cell(for: hexField)?.xPlacement = .leading
        for row in 0..<grid.numberOfRows - 1 { grid.row(at: row).yPlacement = .center }

        let feedback = NSTextField(wrappingLabelWithString: Self.helpText)
        feedback.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        feedback.textColor = .secondaryLabelColor
        feedback.preferredMaxLayoutWidth = width - 2 * inset
        feedback.setAccessibilityLabel("Color entry status")

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelChoice(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let ok = NSButton(title: "OK", target: self, action: #selector(confirm(_:)))
        ok.keyEquivalent = "\r"
        controls += [cancel, ok]
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let buttons = NSStackView(views: [spacer, cancel, ok])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        let stack = NSStackView(views: [heading, message, colorRow, grid, feedback, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(14, after: colorRow)
        stack.setCustomSpacing(14, after: feedback)
        stack.edgeInsets = NSEdgeInsets(top: 18, left: inset, bottom: 18, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * inset),
            feedback.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * inset),
            buttons.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * inset),
            content.widthAnchor.constraint(equalToConstant: width),
            // Room for a two-line message, so feedback never resizes the sheet.
            feedback.heightAnchor.constraint(greaterThanOrEqualToConstant: 30)
        ])
        sheet.contentView = content
        sheet.initialFirstResponder = fields[.red]
        sheet.defaultButtonCell = ok.cell as? NSButtonCell
        self.swatch = swatch
        self.readout = readout
        self.feedback = feedback
        return sheet
    }

    private func makeField(width: CGFloat, accessibilityLabel: String) -> NSTextField {
        let field = NSTextField(string: "")
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.alignment = .right
        field.isAutomaticTextCompletionEnabled = false
        field.delegate = self
        field.setAccessibilityLabel(accessibilityLabel)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return field
    }
}

/// The sheet's preview of the current color. It is not focusable and handles no input.
@MainActor
final class PanelColorSwatch: NSView {
    var color: NSColor { didSet { needsDisplay = true } }

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        bounds.fill()
        NSColor.separatorColor.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}
