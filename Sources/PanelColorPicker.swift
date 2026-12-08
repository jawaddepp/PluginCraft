import AppKit

// Interactive color choice for the ActionJSON `showColorPicker` command.
//
// PluginCraft supports one explicit subset of that command, defined from the public batchPlay
// documentation and the input shape a panel sends: an RGB color whose red, green and blue channels
// are numbers from 0 to 255 in sRGB. The panel runtime (PanelRuntime/color-picker.js) validates the
// descriptor and sends `colorPicker` with `{id, red, green, blue}`; this file validates that request
// again, shows an own color wheel sheet on the panel's host window, and replies once with
// `{id, state: "chosen", red, green, blue}` or `{id, state: "cancelled"}`.
//
// No alpha, CMYK, Lab or other color models are accepted or returned, and choosing a color never
// changes a document, its history, or the editor's foreground or background colors.
//
// The sheet is self-contained: a hue ring around a saturation and brightness plane, a new and
// current color comparison with Reset, hue, saturation and brightness fields, red, green, blue and
// hexadecimal fields, and OK and Cancel. Hue, saturation and brightness are the HSV model of the
// sRGB channels. It uses no shared Colors window (NSColorPanel), so no process-wide chooser, target
// or action is read or changed. An untouched color is returned exactly as requested, fractions
// included; typed values are parsed strictly and refused, never clamped, when invalid. Colors set
// with the wheel or the hue, saturation and brightness fields are whole sRGB channels.
//
// Public Apple API used: NSWindow sheets (`beginSheet(_:completionHandler:)`, `endSheet(_:)`),
// NSView drawing, focus ring masks and mouse and key events, CGImage bitmaps in the sRGB color
// space, NSTextField with NSTextFieldDelegate, NSGridView and NSAccessibility.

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

    /// A color from channels that are already known to be finite and from 0 to 255. Values just
    /// outside that range from floating-point rounding are clamped; anything else non-finite is 0.
    init(clampingRed red: Double, green: Double, blue: Double) {
        func channel(_ value: Double) -> Double {
            let clamped = min(max(value.isFinite ? value : 0, 0), 255)
            return clamped == 0 ? 0 : clamped
        }
        self.red = channel(red)
        self.green = channel(green)
        self.blue = channel(blue)
    }

    /// The same color with every channel rounded to a whole number.
    var wholeChannels: PanelRGBColor {
        PanelRGBColor(clampingRed: red.rounded(), green: green.rounded(), blue: blue.rounded())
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


/// Hue, saturation and brightness of an sRGB color (the HSV model of its channels). Hue is in
/// degrees from 0 up to, not including, 360; saturation and brightness are fractions from 0 to 1.
struct PanelHSB: Sendable, Equatable {
    let hue: Double
    let saturation: Double
    let brightness: Double

    /// Wraps the hue into 0..<360 and clamps saturation and brightness to 0...1. Non-finite values
    /// become 0.
    init(hue: Double, saturation: Double, brightness: Double) {
        self.hue = Self.wrappedHue(hue)
        self.saturation = Self.unit(saturation)
        self.brightness = Self.unit(brightness)
    }

    /// The HSV form of `color`. A gray has no hue and black has neither hue nor saturation; for
    /// those the values of `previous` are kept, so moving through gray or black loses no position.
    init(_ color: PanelRGBColor, keeping previous: PanelHSB? = nil) {
        let red = color.red / 255, green = color.green / 255, blue = color.blue / 255
        let largest = max(red, green, blue)
        let spread = largest - min(red, green, blue)
        guard largest > 0 else {
            self.init(hue: previous?.hue ?? 0, saturation: previous?.saturation ?? 0, brightness: 0)
            return
        }
        guard spread > 0 else {
            self.init(hue: previous?.hue ?? 0, saturation: 0, brightness: largest)
            return
        }
        let sector: Double
        if largest == red { sector = (green - blue) / spread }
        else if largest == green { sector = (blue - red) / spread + 2 }
        else { sector = (red - green) / spread + 4 }
        self.init(hue: sector * 60, saturation: spread / largest, brightness: largest)
    }

    /// The exact sRGB channels of this hue, saturation and brightness.
    var color: PanelRGBColor {
        let (red, green, blue) = Self.unitRGB(hue: hue, saturation: saturation, brightness: brightness)
        return PanelRGBColor(clampingRed: red * 255, green: green * 255, blue: blue * 255)
    }

    /// Unit sRGB channels for a hue in degrees and unit saturation and brightness.
    static func unitRGB(hue: Double, saturation: Double, brightness: Double) -> (Double, Double, Double) {
        let position = wrappedHue(hue) / 60
        let whole = position.rounded(.down)
        let fraction = position - whole
        let value = unit(brightness), chroma = unit(saturation)
        let low = value * (1 - chroma)
        let falling = value * (1 - chroma * fraction)
        let rising = value * (1 - chroma * (1 - fraction))
        switch Int(whole) % 6 {
        case 0: return (value, rising, low)
        case 1: return (falling, value, low)
        case 2: return (low, value, rising)
        case 3: return (low, falling, value)
        case 4: return (rising, low, value)
        default: return (value, low, falling)
        }
    }

    static func wrappedHue(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        var wrapped = degrees.truncatingRemainder(dividingBy: 360)
        if wrapped < 0 { wrapped += 360 }
        // Adding 360 to a tiny negative remainder can round to 360; -0 is reported as 0.
        return wrapped >= 360 || wrapped == 0 ? 0 : wrapped
    }

    private static func unit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        let clamped = min(max(value, 0), 1)
        return clamped == 0 ? 0 : clamped
    }
}

/// What the sheet's wheel and fields hold. It changes `color` only for a valid entry and never
/// clamps or rounds what the user typed; an untouched color keeps its exact initial channels.
struct PanelColorDraft: Equatable {
    enum Field: CaseIterable, Sendable {
        case hue, saturation, brightness, red, green, blue, hex

        var name: String {
            switch self {
            case .hue: "Hue"
            case .saturation: "Saturation"
            case .brightness: "Brightness"
            case .red: "Red"
            case .green: "Green"
            case .blue: "Blue"
            case .hex: "Hex"
            }
        }

        static let channels: [Field] = [.red, .green, .blue]
        static let hsb: [Field] = [.hue, .saturation, .brightness]
    }

    static let emptyChannelMessage = "Enter a value from 0 to 255."
    static let channelSyntaxMessage = "Use digits, with a period for decimals, such as 128 or 12.5."
    static let channelRangeMessage = "Enter a value from 0 to 255."
    static let hueRangeMessage = "Enter a hue from 0 to 360."
    static let percentRangeMessage = "Enter a value from 0 to 100."
    static let hexMessage = "Enter six hexadecimal digits, such as 1A2B3C."

    let initial: PanelRGBColor
    private(set) var color: PanelRGBColor
    /// The wheel position. It follows `color`, but keeps its hue (and, for black, its saturation)
    /// where the color has none, and keeps the exact position set with the wheel or HSB fields.
    private(set) var hsb: PanelHSB
    private(set) var texts: [Field: String] = [:]
    private(set) var errors: [Field: String] = [:]

    init(initial: PanelRGBColor) {
        self.initial = initial
        color = initial
        hsb = PanelHSB(initial)
        rewrite(Field.allCases)
    }

    var isValid: Bool { errors.isEmpty }

    /// Whether anything differs from the initial color: the color, the wheel position, or an entry.
    var isChanged: Bool { self != PanelColorDraft(initial: initial) }

    /// Reconcile edits which did not send a text-change notification. Determine them before
    /// updating dependent fields, so an unchanged old display cannot undo a new entry.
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
            switch field {
            case .hex:
                adopt(try Self.parseHex(text))
                rewrite(Field.channels + Field.hsb)
            case .red, .green, .blue:
                adopt(try color.replacing(field, with: Self.parseChannel(text)))
                rewrite([.hex] + Field.hsb)
            case .hue:
                let hue = try Self.parseDecimal(text, in: 0...360, emptyMessage: Self.hueRangeMessage,
                                                rangeMessage: Self.hueRangeMessage)
                place(PanelHSB(hue: hue, saturation: hsb.saturation, brightness: hsb.brightness))
                rewrite(Field.channels + [.hex])
            case .saturation, .brightness:
                let percent = try Self.parseDecimal(text, in: 0...100, emptyMessage: Self.percentRangeMessage,
                                                    rangeMessage: Self.percentRangeMessage)
                place(field == .saturation
                      ? PanelHSB(hue: hsb.hue, saturation: percent / 100, brightness: hsb.brightness)
                      : PanelHSB(hue: hsb.hue, saturation: hsb.saturation, brightness: percent / 100))
                rewrite(Field.channels + [.hex])
            }
            errors[field] = nil
        } catch let error as PanelColorPickerError {
            errors[field] = error.message
        } catch {
            errors[field] = Self.rangeMessage(for: field)
        }
    }

    /// Moves the hue with the ring or its keys. Saturation and brightness stay where they are.
    mutating func moveHue(to degrees: Double) {
        guard degrees.isFinite else { return }
        let next = PanelHSB(hue: degrees, saturation: hsb.saturation, brightness: hsb.brightness)
        guard next != hsb else { return }
        place(next)
        rewrite([.hue] + Field.channels + [.hex])
    }

    /// Moves saturation and brightness with the plane or its keys. The hue stays where it is.
    mutating func moveTone(saturation: Double, brightness: Double) {
        guard saturation.isFinite, brightness.isFinite else { return }
        let next = PanelHSB(hue: hsb.hue, saturation: saturation, brightness: brightness)
        guard next != hsb else { return }
        place(next)
        rewrite([.saturation, .brightness] + Field.channels + [.hex])
    }

    /// Returns to the exact initial color and clears every entry error.
    mutating func reset() { self = PanelColorDraft(initial: initial) }

    /// A new color from RGB entry. The wheel follows it, keeping hue where the color has none.
    private mutating func adopt(_ next: PanelRGBColor) {
        color = next
        hsb = PanelHSB(next, keeping: hsb)
    }

    /// A new wheel position. The color is its whole-channel sRGB form; the position is kept as it
    /// is, so the handles never jump to a rounded color.
    private mutating func place(_ next: PanelHSB) {
        hsb = next
        color = next.color.wholeChannels
    }

    /// Shows the current value in `fields`, replacing what they held and clearing their errors.
    private mutating func rewrite(_ fields: [Field]) {
        for field in fields {
            switch field {
            case .hue: texts[field] = Self.hueText(hsb.hue)
            case .saturation: texts[field] = Self.percentText(hsb.saturation)
            case .brightness: texts[field] = Self.percentText(hsb.brightness)
            case .red, .green, .blue: texts[field] = Self.text(for: color.value(field))
            case .hex: texts[field] = color.hex
            }
            errors[field] = nil
        }
    }

    private static func rangeMessage(for field: Field) -> String {
        switch field {
        case .hex: hexMessage
        case .hue: hueRangeMessage
        case .saturation, .brightness: percentRangeMessage
        case .red, .green, .blue: channelRangeMessage
        }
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

    /// Whole degrees from 0 to 359.
    static func hueText(_ hue: Double) -> String { String(Int(PanelHSB.wrappedHue(hue).rounded()) % 360) }

    /// A unit fraction as whole percent.
    static func percentText(_ fraction: Double) -> String { String(Int((fraction * 100).rounded())) }

    /// Reads a channel typed as plain decimal digits with at most one period (surrounding spaces are
    /// ignored). Signs, exponents, grouping and values outside 0...255 are refused, not clamped.
    static func parseChannel(_ text: String) throws(PanelColorPickerError) -> Double {
        try parseDecimal(text, in: PanelRGBColor.channelRange, emptyMessage: emptyChannelMessage,
                         rangeMessage: channelRangeMessage)
    }

    /// Reads plain decimal digits with at most one period within `range`, refusing anything else.
    static func parseDecimal(_ text: String, in range: ClosedRange<Double>, emptyMessage: String,
                             rangeMessage: String) throws(PanelColorPickerError) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw PanelColorPickerError(emptyMessage) }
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
        guard value.isFinite, range.contains(value) else { throw PanelColorPickerError(rangeMessage) }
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

    /// One channel; `field` is red, green or blue.
    func value(_ field: PanelColorDraft.Field) -> Double {
        switch field {
        case .red: red
        case .green: green
        default: blue
        }
    }

    /// The color with one channel replaced; `field` is red, green or blue.
    func replacing(_ field: PanelColorDraft.Field, with value: Double) throws -> PanelRGBColor {
        switch field {
        case .red: try PanelRGBColor(red: value, green: green, blue: blue)
        case .green: try PanelRGBColor(red: red, green: value, blue: blue)
        default: try PanelRGBColor(red: red, green: green, blue: value)
        }
    }
}

/// Where things are on the wheel, in points with the origin at the bottom left and y up. The hue
/// ring has red at the top and hues increasing clockwise; the plane inside it has saturation from
/// left to right and brightness from bottom to top.
struct PanelColorWheelGeometry: Equatable {
    enum Region: Equatable { case ring, plane }

    static let ringWidth: CGFloat = 20
    static let ringHandleRadius: CGFloat = 13
    static let toneHandleRadius: CGFloat = 7
    /// Pointer movement closer than this to the center has no reliable angle and keeps the hue.
    static let centerDeadZone: CGFloat = 3

    let side: CGFloat
    let center: CGPoint
    let outerRadius: CGFloat
    let innerRadius: CGFloat
    let planeRect: CGRect

    init(side: CGFloat) {
        self.side = side
        center = CGPoint(x: side / 2, y: side / 2)
        // Room outside the ring for the hue handle, which is wider than the ring.
        outerRadius = side / 2 - (Self.ringHandleRadius - Self.ringWidth / 2) - 2
        innerRadius = outerRadius - Self.ringWidth
        let half = ((innerRadius - 8) / 2.squareRoot()).rounded(.down)
        planeRect = CGRect(x: center.x - half, y: center.y - half, width: 2 * half, height: 2 * half)
    }

    var ringMidRadius: CGFloat { (outerRadius + innerRadius) / 2 }

    func distanceFromCenter(_ point: CGPoint) -> CGFloat { hypot(point.x - center.x, point.y - center.y) }

    /// The surface a pointer press at `point` belongs to: the plane when inside it, the ring when
    /// on or outside the ring, and otherwise whichever of the two is nearer.
    func region(at point: CGPoint) -> Region {
        if planeContains(point) { return .plane }
        let distance = distanceFromCenter(point)
        if distance >= innerRadius { return .ring }
        let dx = max(planeRect.minX - point.x, 0, point.x - planeRect.maxX)
        let dy = max(planeRect.minY - point.y, 0, point.y - planeRect.maxY)
        return hypot(dx, dy) <= innerRadius - distance ? .plane : .ring
    }

    func planeContains(_ point: CGPoint) -> Bool {
        (planeRect.minX...planeRect.maxX).contains(point.x) && (planeRect.minY...planeRect.maxY).contains(point.y)
    }

    /// The hue in the direction of `point` from the center, or nil too close to the center.
    func hue(at point: CGPoint) -> Double? {
        let dx = point.x - center.x, dy = point.y - center.y
        guard hypot(dx, dy) >= Self.centerDeadZone else { return nil }
        return PanelHSB.wrappedHue(Double(atan2(dx, dy)) * 180 / .pi)
    }

    func point(hue: Double, radius: CGFloat) -> CGPoint {
        let angle = PanelHSB.wrappedHue(hue) * .pi / 180
        return CGPoint(x: center.x + radius * CGFloat(sin(angle)), y: center.y + radius * CGFloat(cos(angle)))
    }

    /// Saturation and brightness at `point`, clamped to the plane's edges.
    func tone(at point: CGPoint) -> (saturation: Double, brightness: Double) {
        func unit(_ value: CGFloat) -> Double { Double(min(max(value, 0), 1)) }
        return (unit((point.x - planeRect.minX) / planeRect.width), unit((point.y - planeRect.minY) / planeRect.height))
    }

    func point(saturation: Double, brightness: Double) -> CGPoint {
        CGPoint(x: planeRect.minX + CGFloat(saturation) * planeRect.width,
                y: planeRect.minY + CGFloat(brightness) * planeRect.height)
    }
}

/// One pointer drag on the wheel. A press on a handle keeps the handle's offset from the pointer,
/// so grabbing a handle never moves it; a press elsewhere moves the handle to the pointer. A drag
/// stays on the surface it started on.
enum PanelColorWheelDrag: Equatable {
    /// Degrees added to the pointer's angle.
    case hue(offset: Double)
    /// Points added to the pointer's position.
    case tone(dx: CGFloat, dy: CGFloat)

    static func begin(at point: CGPoint, in geometry: PanelColorWheelGeometry, current: PanelHSB) -> PanelColorWheelDrag {
        let toneHandle = geometry.point(saturation: current.saturation, brightness: current.brightness)
        if hypot(point.x - toneHandle.x, point.y - toneHandle.y) <= PanelColorWheelGeometry.toneHandleRadius + 3 {
            return .tone(dx: toneHandle.x - point.x, dy: toneHandle.y - point.y)
        }
        let hueHandle = geometry.point(hue: current.hue, radius: geometry.ringMidRadius)
        if hypot(point.x - hueHandle.x, point.y - hueHandle.y) <= PanelColorWheelGeometry.ringHandleRadius + 2,
           let pointer = geometry.hue(at: point) {
            return .hue(offset: current.hue - pointer)
        }
        switch geometry.region(at: point) {
        case .ring: return .hue(offset: 0)
        case .plane: return .tone(dx: 0, dy: 0)
        }
    }

    /// The wheel position for the pointer at `point`, or nil when the pointer gives no hue.
    func position(at point: CGPoint, in geometry: PanelColorWheelGeometry, current: PanelHSB) -> PanelHSB? {
        switch self {
        case .hue(let offset):
            guard let pointer = geometry.hue(at: point) else { return nil }
            return PanelHSB(hue: pointer + offset, saturation: current.saturation, brightness: current.brightness)
        case .tone(let dx, let dy):
            let tone = geometry.tone(at: CGPoint(x: point.x + dx, y: point.y + dy))
            return PanelHSB(hue: current.hue, saturation: tone.saturation, brightness: tone.brightness)
        }
    }
}

/// The wheel's own bitmaps, computed pixel by pixel with `PanelHSB.unitRGB` in the sRGB color
/// space. Row 0 is the top of the image.
enum PanelColorWheelArt {
    /// A square image of the hue ring at full saturation and brightness, centered, with
    /// antialiased edges and transparency elsewhere. Radii are in pixels.
    static func ringImage(pixelSide: Int, outerRadius: Double, innerRadius: Double) -> CGImage? {
        let center = Double(pixelSide) / 2
        return image(width: pixelSide, height: pixelSide) { column, row in
            let dx = Double(column) + 0.5 - center, dy = center - (Double(row) + 0.5)
            let distance = (dx * dx + dy * dy).squareRoot()
            let coverage = min(max(outerRadius - distance + 0.5, 0), 1) * min(max(distance - innerRadius + 0.5, 0), 1)
            guard coverage > 0 else { return (0, 0, 0, 0) }
            let (red, green, blue) = PanelHSB.unitRGB(hue: atan2(dx, dy) * 180 / .pi, saturation: 1, brightness: 1)
            return (red, green, blue, coverage)
        }
    }

    /// The saturation and brightness plane for `hue`: saturation from left to right, brightness
    /// from bottom to top, sampled at pixel centers.
    static func planeImage(hue: Double, pixelWidth: Int, pixelHeight: Int) -> CGImage? {
        image(width: pixelWidth, height: pixelHeight) { column, row in
            let saturation = (Double(column) + 0.5) / Double(pixelWidth)
            let brightness = 1 - (Double(row) + 0.5) / Double(pixelHeight)
            let (red, green, blue) = PanelHSB.unitRGB(hue: hue, saturation: saturation, brightness: brightness)
            return (red, green, blue, 1)
        }
    }

    /// An 8-bit premultiplied RGBA sRGB image; `pixel` returns unpremultiplied unit components.
    private static func image(width: Int, height: Int,
                              pixel: (Int, Int) -> (Double, Double, Double, Double)) -> CGImage? {
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        func byte(_ value: Double) -> UInt8 { UInt8(min(max(value, 0), 1) * 255 + 0.5) }
        for row in 0..<height {
            for column in 0..<width {
                let (red, green, blue, alpha) = pixel(column, row)
                let offset = (row * width + column) * 4
                bytes[offset] = byte(red * alpha)
                bytes[offset + 1] = byte(green * alpha)
                bytes[offset + 2] = byte(blue * alpha)
                bytes[offset + 3] = byte(alpha)
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// A selection handle that reads on any color: a white ring between two dark hairlines.
    @MainActor
    static func drawHandle(at center: CGPoint, radius: CGFloat, fill: NSColor) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        fill.setFill()
        NSBezierPath(ovalIn: rect).fill()
        let outer = NSBezierPath(ovalIn: rect.insetBy(dx: -0.5, dy: -0.5))
        outer.lineWidth = 1
        NSColor(white: 0, alpha: 0.55).setStroke()
        outer.stroke()
        let white = NSBezierPath(ovalIn: rect.insetBy(dx: 1.25, dy: 1.25))
        white.lineWidth = 2.5
        NSColor.white.setStroke()
        white.stroke()
        let inner = NSBezierPath(ovalIn: rect.insetBy(dx: 2.75, dy: 2.75))
        inner.lineWidth = 0.75
        NSColor(white: 0, alpha: 0.35).setStroke()
        inner.stroke()
    }
}

/// The color wheel: a hue ring around a saturation and brightness plane. Each surface is its own
/// focusable, accessible view; pointer presses anywhere on the wheel are routed by geometry. The
/// wheel shows `hsb` and reports moves through `onHue` and `onTone`; its owner sets `hsb` back.
@MainActor
final class PanelColorWheel: NSView {
    let geometry: PanelColorWheelGeometry
    let ring: PanelHueRingView
    let plane: PanelTonePlaneView
    var onHue: (@MainActor (Double) -> Void)?
    var onTone: (@MainActor (Double, Double) -> Void)?
    private(set) var drag: PanelColorWheelDrag?

    var hsb: PanelHSB {
        didSet {
            guard hsb != oldValue else { return }
            ring.needsDisplay = true
            plane.needsDisplay = true
            if hsb.hue != oldValue.hue { NSAccessibility.post(element: ring, notification: .valueChanged) }
            if hsb.saturation != oldValue.saturation {
                NSAccessibility.post(element: plane.saturationElement, notification: .valueChanged)
            }
            if hsb.brightness != oldValue.brightness {
                NSAccessibility.post(element: plane.brightnessElement, notification: .valueChanged)
            }
        }
    }

    init(side: CGFloat, hsb: PanelHSB) {
        geometry = PanelColorWheelGeometry(side: side)
        self.hsb = hsb
        ring = PanelHueRingView(frame: NSRect(x: 0, y: 0, width: side, height: side))
        let margin = PanelTonePlaneView.margin
        plane = PanelTonePlaneView(frame: geometry.planeRect.insetBy(dx: -margin, dy: -margin))
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        ring.wheel = self
        plane.wheel = self
        addSubview(ring)
        addSubview(plane)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Color wheel")
        ring.nextKeyView = plane
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }
    override var intrinsicContentSize: NSSize { NSSize(width: geometry.side, height: geometry.side) }

    /// Starts a drag at `point` in wheel coordinates and applies it at once.
    func beginDrag(at point: CGPoint) {
        let drag = PanelColorWheelDrag.begin(at: point, in: geometry, current: hsb)
        self.drag = drag
        if case .hue = drag { window?.makeFirstResponder(ring) } else { window?.makeFirstResponder(plane) }
        continueDrag(at: point)
    }

    func continueDrag(at point: CGPoint) {
        guard let drag, let next = drag.position(at: point, in: geometry, current: hsb), next != hsb else { return }
        switch drag {
        case .hue: onHue?(next.hue)
        case .tone: onTone?(next.saturation, next.brightness)
        }
    }

    func endDrag() { drag = nil }

    func stepHue(by degrees: Double) { onHue?(hsb.hue + degrees) }

    func stepTone(saturation: Double, brightness: Double) {
        onTone?(min(max(hsb.saturation + saturation, 0), 1), min(max(hsb.brightness + brightness, 0), 1))
    }

    fileprivate func pointer(_ event: NSEvent, phase: NSEvent.EventType) {
        let point = convert(event.locationInWindow, from: nil)
        switch phase {
        case .leftMouseDown: beginDrag(at: point)
        case .leftMouseDragged: continueDrag(at: point)
        default:
            continueDrag(at: point)
            endDrag()
        }
    }

    /// The pixel density to draw bitmaps at: the window's, or 2 when drawn offscreen.
    fileprivate var drawingScale: CGFloat { window?.backingScaleFactor ?? 2 }
}

/// Shared pointer handling for the wheel's surfaces.
@MainActor
class PanelColorWheelSurface: NSView {
    weak var wheel: PanelColorWheel?

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { wheel?.pointer(event, phase: .leftMouseDown) }
    override func mouseDragged(with event: NSEvent) { wheel?.pointer(event, phase: .leftMouseDragged) }
    override func mouseUp(with event: NSEvent) { wheel?.pointer(event, phase: .leftMouseUp) }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
}

/// The hue ring. Arrow keys move the hue by 1 degree, or 10 with Shift.
@MainActor
final class PanelHueRingView: PanelColorWheelSurface {
    private var cache: (pixels: Int, image: CGImage)?

    override func draw(_ dirtyRect: NSRect) {
        guard let wheel, let context = NSGraphicsContext.current?.cgContext else { return }
        let geometry = wheel.geometry
        let scale = wheel.drawingScale
        let pixels = Int((geometry.side * scale).rounded())
        if cache?.pixels != pixels,
           let image = PanelColorWheelArt.ringImage(pixelSide: pixels, outerRadius: Double(geometry.outerRadius * scale),
                                                     innerRadius: Double(geometry.innerRadius * scale)) {
            cache = (pixels, image)
        }
        if let image = cache?.image {
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: geometry.side, height: geometry.side))
        }
        NSColor.separatorColor.setStroke()
        for radius in [geometry.outerRadius + 0.5, geometry.innerRadius - 0.5] {
            let edge = NSBezierPath(ovalIn: CGRect(x: geometry.center.x - radius, y: geometry.center.y - radius,
                                                   width: 2 * radius, height: 2 * radius))
            edge.lineWidth = 1
            edge.stroke()
        }
        let hue = wheel.hsb.hue
        PanelColorWheelArt.drawHandle(at: geometry.point(hue: hue, radius: geometry.ringMidRadius),
                                      radius: PanelColorWheelGeometry.ringHandleRadius,
                                      fill: PanelHSB(hue: hue, saturation: 1, brightness: 1).color.nsColor)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cache = nil
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        guard let geometry = wheel?.geometry else { return }
        let path = NSBezierPath()
        for radius in [geometry.outerRadius, geometry.innerRadius] {
            path.appendOval(in: CGRect(x: geometry.center.x - radius, y: geometry.center.y - radius,
                                       width: 2 * radius, height: 2 * radius))
        }
        path.windingRule = .evenOdd
        path.fill()
    }

    override func keyDown(with event: NSEvent) {
        let step: Double = event.modifierFlags.contains(.shift) ? 10 : 1
        switch event.specialKey {
        case .rightArrow?, .upArrow?: wheel?.stepHue(by: step)
        case .leftArrow?, .downArrow?: wheel?.stepHue(by: -step)
        default: super.keyDown(with: event)
        }
    }

    private var hueDegrees: Int { Int((wheel?.hsb.hue ?? 0).rounded()) % 360 }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityLabel() -> String? { "Hue" }
    override func accessibilityValue() -> Any? { NSNumber(value: hueDegrees) }
    override func accessibilityValueDescription() -> String? { "\(hueDegrees) degrees" }
    override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: 359) }
    override func accessibilityPerformIncrement() -> Bool { wheel?.stepHue(by: 10); return true }
    override func accessibilityPerformDecrement() -> Bool { wheel?.stepHue(by: -10); return true }
}

/// The saturation and brightness plane for the current hue. Left and Right move saturation, Up and
/// Down move brightness, by 1 percent or 10 with Shift. VoiceOver sees two adjustable values.
@MainActor
final class PanelTonePlaneView: PanelColorWheelSurface {
    /// Transparent room around the plane so the handle is not clipped at the edges.
    static let margin: CGFloat = PanelColorWheelGeometry.toneHandleRadius + 3

    private var cache: (hue: Double, pixels: Int, image: CGImage)?
    private(set) lazy var saturationElement = PanelToneAxisElement(plane: self, axis: .saturation)
    private(set) lazy var brightnessElement = PanelToneAxisElement(plane: self, axis: .brightness)

    /// The plane itself in this view's coordinates.
    var planeBounds: NSRect { bounds.insetBy(dx: Self.margin, dy: Self.margin) }

    override func draw(_ dirtyRect: NSRect) {
        guard let wheel, let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = planeBounds
        let hue = wheel.hsb.hue
        let pixels = Int((rect.width * wheel.drawingScale).rounded())
        if cache?.hue != hue || cache?.pixels != pixels,
           let image = PanelColorWheelArt.planeImage(hue: hue, pixelWidth: pixels, pixelHeight: pixels) {
            cache = (hue, pixels, image)
        }
        if let image = cache?.image {
            context.interpolationQuality = .high
            context.draw(image, in: rect)
        }
        NSColor.separatorColor.setStroke()
        let edge = NSBezierPath(rect: rect.insetBy(dx: -0.5, dy: -0.5))
        edge.lineWidth = 1
        edge.stroke()
        let handle = wheel.geometry.point(saturation: wheel.hsb.saturation, brightness: wheel.hsb.brightness)
        PanelColorWheelArt.drawHandle(at: CGPoint(x: handle.x - frame.minX, y: handle.y - frame.minY),
                                      radius: PanelColorWheelGeometry.toneHandleRadius,
                                      fill: wheel.hsb.color.nsColor)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cache = nil
        needsDisplay = true
    }

    override var focusRingMaskBounds: NSRect { planeBounds }
    override func drawFocusRingMask() { planeBounds.fill() }

    override func keyDown(with event: NSEvent) {
        let step = event.modifierFlags.contains(.shift) ? 0.1 : 0.01
        switch event.specialKey {
        case .rightArrow?: wheel?.stepTone(saturation: step, brightness: 0)
        case .leftArrow?: wheel?.stepTone(saturation: -step, brightness: 0)
        case .upArrow?: wheel?.stepTone(saturation: 0, brightness: step)
        case .downArrow?: wheel?.stepTone(saturation: 0, brightness: -step)
        default: super.keyDown(with: event)
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "Saturation and brightness" }
    override func accessibilityChildren() -> [Any]? { [saturationElement, brightnessElement] }
}

/// One axis of the plane for VoiceOver: an adjustable value in percent. NSAccessibilityElement is
/// not main-actor isolated, but AppKit calls accessibility on the main thread.
final class PanelToneAxisElement: NSAccessibilityElement {
    enum Axis: Sendable { case saturation, brightness }

    let axis: Axis
    nonisolated(unsafe) private weak var plane: PanelTonePlaneView?

    @MainActor
    init(plane: PanelTonePlaneView, axis: Axis) {
        self.axis = axis
        super.init()
        self.plane = plane
        setAccessibilityParent(plane)
    }

    private func onMain<T: Sendable>(_ work: @MainActor (PanelTonePlaneView?) -> T) -> T {
        let plane = plane
        return MainActor.assumeIsolated { work(plane) }
    }

    private var percent: Int {
        let axis = axis
        return onMain { plane in
            guard let hsb = plane?.wheel?.hsb else { return 0 }
            return Int(((axis == .saturation ? hsb.saturation : hsb.brightness) * 100).rounded())
        }
    }

    private func step(_ amount: Double) -> Bool {
        let axis = axis
        return onMain { plane in
            guard let wheel = plane?.wheel else { return false }
            if axis == .saturation { wheel.stepTone(saturation: amount, brightness: 0) }
            else { wheel.stepTone(saturation: 0, brightness: amount) }
            return true
        }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityLabel() -> String? { axis == .saturation ? "Saturation" : "Brightness" }
    override func accessibilityValue() -> Any? { NSNumber(value: percent) }
    override func accessibilityValueDescription() -> String? { "\(percent) percent" }
    override func accessibilityMinValue() -> Any? { NSNumber(value: 0) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: 100) }
    override func accessibilityFrameInParentSpace() -> NSRect { onMain { $0?.planeBounds ?? .zero } }
    override func accessibilityPerformIncrement() -> Bool { step(0.1) }
    override func accessibilityPerformDecrement() -> Bool { step(-0.1) }
}

/// The new color above the current (initial) color. It is not focusable and handles no input.
@MainActor
final class PanelColorComparison: NSView {
    var newColor: NSColor { didSet { needsDisplay = true } }
    let currentColor: NSColor

    init(current: NSColor) {
        newColor = current
        currentColor = current
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("New and current color")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        newColor.setFill()
        NSRect(x: 0, y: bounds.midY, width: bounds.width, height: bounds.height / 2).fill()
        currentColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        outline.lineWidth = 1
        outline.stroke()
    }
}

/// The color editor's content: the wheel, the comparison with Reset, the fields, and OK and
/// Cancel. It holds the draft and reports OK with the exact chosen channels, or Cancel. It shows
/// nothing by itself; `PanelColorSheet` puts `view` in a sheet.
@MainActor
final class PanelColorEditor: NSObject, NSTextFieldDelegate {
    static let wheelSide: CGFloat = 280
    static let width: CGFloat = 600

    let view = NSView()
    let wheel: PanelColorWheel
    let resetButton = NSButton(title: "Reset", target: nil, action: nil)
    let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    let okButton = NSButton(title: "OK", target: nil, action: nil)
    private(set) var draft: PanelColorDraft
    private(set) var fields: [PanelColorDraft.Field: NSTextField] = [:]
    private let comparison: PanelColorComparison
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private var announcedError: String?
    var onConfirm: (@MainActor (PanelRGBColor) -> Void)?
    var onCancel: (@MainActor () -> Void)?

    init(initial: PanelRGBColor, title: String) {
        draft = PanelColorDraft(initial: initial)
        wheel = PanelColorWheel(side: Self.wheelSide, hsb: draft.hsb)
        comparison = PanelColorComparison(current: initial.nsColor)
        super.init()
        for field in PanelColorDraft.Field.allCases { fields[field] = makeField(field) }
        wheel.onHue = { [weak self] hue in self?.moved { $0.moveHue(to: hue) } }
        wheel.onTone = { [weak self] saturation, brightness in
            self?.moved { $0.moveTone(saturation: saturation, brightness: brightness) }
        }
        resetButton.target = self
        resetButton.action = #selector(reset(_:))
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        okButton.target = self
        okButton.action = #selector(confirm(_:))
        layOut(title: title)
        render()
    }

    /// The control that has keyboard focus when the sheet opens.
    var initialFocus: NSView? { fields[.hex] }

    /// Disconnects every control from the editor; afterwards it reports nothing.
    func tearDown() {
        onConfirm = nil
        onCancel = nil
        wheel.onHue = nil
        wheel.onTone = nil
        wheel.endDrag()
        for button in [resetButton, cancelButton, okButton] {
            button.target = nil
            button.action = nil
        }
        for field in fields.values { field.delegate = nil }
    }

    /// OK: takes what each field shows now, so an edit no change notification reported still
    /// counts, then reports the exact color or points at the first invalid entry.
    @objc func confirm(_ sender: Any?) {
        draft.reconcile(fields.mapValues { $0.stringValue })
        render()
        if let invalid = draft.firstError {
            if let control = fields[invalid.field] { view.window?.makeFirstResponder(control) }
            announce("\(invalid.field.name): \(invalid.message)")
            return
        }
        onConfirm?(draft.color)
    }

    @objc func cancel(_ sender: Any?) { onCancel?() }

    @objc func reset(_ sender: Any?) {
        draft.reset()
        render()
    }

    private func moved(_ change: (inout PanelColorDraft) -> Void) {
        change(&draft)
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
            cancel(control)
            return true
        default:
            return false
        }
    }

    private func fieldEdited(_ notification: Notification) {
        guard let control = notification.object as? NSTextField,
              let field = fields.first(where: { $0.value === control })?.key else { return }
        draft.edit(field, text: control.stringValue)
        render()
    }

    /// Shows the draft in every control. A field's text is replaced only when it differs, so the
    /// field the user is typing in keeps its text and insertion point.
    private func render() {
        for (field, control) in fields {
            let text = draft.texts[field] ?? ""
            if control.stringValue != text { control.stringValue = text }
            let error = draft.errors[field]
            control.textColor = error == nil ? .controlTextColor : .systemRed
            control.setAccessibilityHelp(error)
        }
        wheel.hsb = draft.hsb
        comparison.newColor = draft.color.nsColor
        comparison.setAccessibilityValueDescription(
            "New: \(draft.color.spokenDescription). Current: \(draft.initial.spokenDescription).")
        resetButton.isEnabled = draft.isChanged
        if let invalid = draft.firstError {
            let others = draft.errors.count - 1
            let message = "\(invalid.field.name): \(invalid.message)" + (others > 0 ? " (\(others) more)" : "")
            feedback.stringValue = message
            if announcedError != message { announce(message) }
            announcedError = message
        } else {
            feedback.stringValue = ""
            announcedError = nil
        }
    }

    private func announce(_ message: String) {
        NSAccessibility.post(element: feedback, notification: .announcementRequested,
                             userInfo: [.announcement: message,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func makeField(_ field: PanelColorDraft.Field) -> NSTextField {
        let control = NSTextField(string: "")
        control.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        control.alignment = field == .hex ? .left : .right
        control.isAutomaticTextCompletionEnabled = false
        control.delegate = self
        control.translatesAutoresizingMaskIntoConstraints = false
        let width: CGFloat
        switch field {
        case .hue:
            control.setAccessibilityLabel("Hue in degrees, 0 to 360")
            width = 48
        case .saturation, .brightness:
            control.setAccessibilityLabel("\(field.name) in percent, 0 to 100")
            width = 48
        case .red, .green, .blue:
            control.setAccessibilityLabel("\(field.name), 0 to 255")
            width = 64
        case .hex:
            control.setAccessibilityLabel("Hexadecimal color, six digits")
            control.placeholderString = "RRGGBB"
            width = 64
        }
        control.widthAnchor.constraint(equalToConstant: width).isActive = true
        return control
    }

    private func label(_ text: String, secondary: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: secondary ? NSFont.smallSystemFontSize : NSFont.systemFontSize)
        label.textColor = secondary ? .secondaryLabelColor : .labelColor
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        return label
    }

    private func layOut(title: String) {
        let inset: CGFloat = 20
        let heading = NSTextField(labelWithString: "Choose a Color")
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let source = label(title, secondary: true)
        source.lineBreakMode = .byTruncatingTail
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        source.setContentHuggingPriority(.defaultLow, for: .horizontal)
        source.setAccessibilityLabel("For \(title)")

        let newCaption = label("New", secondary: true)
        let currentCaption = label("Current", secondary: true)
        newCaption.setAccessibilityElement(false)
        currentCaption.setAccessibilityElement(false)
        resetButton.controlSize = .small
        resetButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        resetButton.bezelStyle = .rounded
        resetButton.setAccessibilityHelp("Return to the current color.")

        func row(_ left: PanelColorDraft.Field, unit: String, _ right: PanelColorDraft.Field) -> [NSView] {
            [label(left.name), fields[left]!, label(unit, secondary: true), label(right.name), fields[right]!]
        }
        let empty = NSGridCell.emptyContentView
        let grid = NSGridView(views: [row(.hue, unit: "°", .red), row(.saturation, unit: "%", .green),
                                      row(.brightness, unit: "%", .blue),
                                      [empty, empty, empty, label("Hex"), fields[.hex]!]])
        grid.rowSpacing = 8
        grid.columnSpacing = 6
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 2).xPlacement = .leading
        grid.column(at: 2).trailingPadding = 8
        grid.column(at: 3).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.column(at: 4).xPlacement = .leading

        feedback.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        feedback.textColor = .systemRed
        feedback.setAccessibilityLabel("Color entry status")

        cancelButton.keyEquivalent = "\u{1b}"
        okButton.keyEquivalent = "\r"
        for button in [cancelButton, okButton] { button.bezelStyle = .rounded }

        let views: [NSView] = [heading, source, wheel, comparison, newCaption, currentCaption, resetButton, grid,
                               feedback, cancelButton, okButton]
        for subview in views {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let column = NSLayoutGuide()
        view.addLayoutGuide(column)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: Self.width),
            heading.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            heading.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            source.firstBaselineAnchor.constraint(equalTo: heading.firstBaselineAnchor),
            source.leadingAnchor.constraint(equalTo: heading.trailingAnchor, constant: 8),
            source.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -inset),

            wheel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            wheel.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 14),
            wheel.widthAnchor.constraint(equalToConstant: Self.wheelSide),
            wheel.heightAnchor.constraint(equalToConstant: Self.wheelSide),

            column.leadingAnchor.constraint(equalTo: wheel.trailingAnchor, constant: 24),
            column.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            column.topAnchor.constraint(equalTo: wheel.topAnchor, constant: 6),
            column.bottomAnchor.constraint(equalTo: wheel.bottomAnchor),

            comparison.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            comparison.topAnchor.constraint(equalTo: column.topAnchor),
            comparison.widthAnchor.constraint(equalToConstant: 120),
            comparison.heightAnchor.constraint(equalToConstant: 72),
            newCaption.leadingAnchor.constraint(equalTo: comparison.trailingAnchor, constant: 10),
            newCaption.centerYAnchor.constraint(equalTo: comparison.topAnchor, constant: 18),
            currentCaption.leadingAnchor.constraint(equalTo: newCaption.leadingAnchor),
            currentCaption.centerYAnchor.constraint(equalTo: comparison.bottomAnchor, constant: -18),
            resetButton.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            resetButton.centerYAnchor.constraint(equalTo: currentCaption.centerYAnchor),
            resetButton.leadingAnchor.constraint(greaterThanOrEqualTo: currentCaption.trailingAnchor, constant: 8),

            grid.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: column.trailingAnchor),
            grid.topAnchor.constraint(equalTo: comparison.bottomAnchor, constant: 22),
            feedback.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            feedback.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            feedback.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 10),
            // Room for a two-line message, so feedback never resizes the sheet.
            feedback.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            feedback.bottomAnchor.constraint(lessThanOrEqualTo: column.bottomAnchor),

            okButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            okButton.topAnchor.constraint(equalTo: wheel.bottomAnchor, constant: 20),
            okButton.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18),
            okButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            cancelButton.trailingAnchor.constraint(equalTo: okButton.leadingAnchor, constant: -12),
            cancelButton.centerYAnchor.constraint(equalTo: okButton.centerYAnchor),
            cancelButton.widthAnchor.constraint(equalTo: okButton.widthAnchor)
        ])
        feedback.preferredMaxLayoutWidth = Self.width - 2 * inset - Self.wheelSide - 24

        // Keyboard order: the wheel, the fields down each column, Reset, then the buttons.
        let order: [NSView] = [wheel.ring, wheel.plane] + PanelColorDraft.Field.allCases.compactMap { fields[$0] }
            + [resetButton, cancelButton, okButton]
        for (index, current) in order.enumerated() { current.nextKeyView = order[(index + 1) % order.count] }
    }
}

/// The color editor in a sheet on the panel's host window. It uses no shared panel and no
/// process-wide target, and it changes nothing outside the sheet.
@MainActor
final class PanelColorSheet: NSObject, PanelColorPresenting {
    private weak var hostWindow: NSWindow?
    private let title: String
    private var editor: PanelColorEditor?
    private var sheet: NSPanel?
    private var finish: (@MainActor (PanelColorPresentationEnd) -> Void)?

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
        let editor = PanelColorEditor(initial: initial, title: title)
        editor.onConfirm = { [weak self] color in self?.end(.chosen(color)) }
        editor.onCancel = { [weak self] in self?.end(.cancelled) }
        let sheet = makeSheet(editor)
        self.editor = editor
        self.sheet = sheet
        self.finish = finish
        NotificationCenter.default.addObserver(self, selector: #selector(hostWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: host)
        host.beginSheet(sheet, completionHandler: nil)
        if let focus = editor.initialFocus { sheet.makeFirstResponder(focus) }
    }

    func dismiss() {
        finish = nil
        NotificationCenter.default.removeObserver(self)
        editor?.tearDown()
        if let sheet {
            self.sheet = nil
            sheet.makeFirstResponder(nil)
            if let parent = sheet.sheetParent { parent.endSheet(sheet) }
            sheet.orderOut(nil)
        }
        editor = nil
    }

    private func end(_ outcome: PanelColorPresentationEnd) {
        guard let finish else { return }
        self.finish = nil
        finish(outcome)
    }

    @objc private func hostWillClose(_ notification: Notification) { end(.cancelled) }

    private func makeSheet(_ editor: PanelColorEditor) -> NSPanel {
        let content = editor.view
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let sheet = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                            backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.title = "Choose a Color"
        sheet.setAccessibilityTitle("Choose a Color")
        sheet.autorecalculatesKeyViewLoop = false
        sheet.contentView = content
        sheet.initialFirstResponder = editor.initialFocus
        sheet.defaultButtonCell = editor.okButton.cell as? NSButtonCell
        return sheet
    }
}
