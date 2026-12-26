import AppKit
import CoreImage.CIFilterBuiltins
import CoreText
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct UtilityPanel: View {
    let id: String

    var body: some View {
        switch id {
        case "units": UtilityCalculator(converting: true)
        case "percent": UtilityCalculator(converting: false)
        case "watch": UtilityClockPanel(clock: .watch)
        case "countdown": UtilityClockPanel(clock: .countdown)
        case "draw": UtilityDrawPanel()
        case "symbols": UtilitySymbolPanel()
        case "qr": UtilityQRPanel()
        default: EmptyView()
        }
    }
}

private struct UtilityCopy: View {
    let text: String
    var title = "Copy"
    var iconOnly = false
    @State private var copied = false

    var body: some View {
        Button {
            Q.copy(text)
            copied = true
        } label: {
            let label = Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc")
            if iconOnly { label.labelStyle(.iconOnly) } else { label }
        }
        .help(copied ? "Copied" : title)
        .disabled(text.isEmpty)
        .onChange(of: text) { copied = false }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

// MARK: - Data size and percentages

enum UtilityNumbers {
    static let units = ["B", "KB", "MB", "GB", "TB"]
    static let names = ["Bytes", "Kilobytes", "Megabytes", "Gigabytes", "Terabytes"]
    static let rates: ClosedRange<Decimal> = -10000...10000

    struct Row: Identifiable {
        let label: String
        let value: String
        var unit = ""
        var id: String { label }
        var line: String { unit.isEmpty ? "\(label) → \(value)" : "\(value) \(unit)" }
    }

    // Keep a lone comma or dot decimal. Accept grouped amounts from invoices
    // only when the grouping pattern is unambiguous and every group is valid.
    private static func normalized(_ raw: String, rate: Bool) -> String? {
        // Avoid scanning a pasted document several times on the UI thread.
        guard raw.utf8.count <= 640 else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if rate && value.last == "%" {
            value.removeLast()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        guard value.utf8.count <= 160 else { return nil }
        if value.first == "−" { value = "-" + value.dropFirst() }
        let marks = value.filter { $0 == "." || $0 == "," }
        let spaced = value.contains { $0 == " " || $0 == "\u{00a0}" || $0 == "\u{202f}" }
        if !spaced && marks.count < 2 { return value.replacingOccurrences(of: ",", with: ".") }

        let sign = value.first == "-" || value.first == "+" ? String(value.removeFirst()) : ""
        if spaced {
            value = value.replacingOccurrences(of: "\u{00a0}", with: " ")
                .replacingOccurrences(of: "\u{202f}", with: " ")
        }
        let grouping: Character = spaced ? " " : (marks.first ?? " ")
        let decimal = marks.first { $0 != grouping }
        let parts = decimal.map { value.split(separator: $0, omittingEmptySubsequences: false) } ?? [value[...]]
        guard let whole = parts.first, parts.count <= 2 else { return nil }
        let groups = whole.split(separator: grouping, omittingEmptySubsequences: false)
        guard let first = groups.first, groups.count >= 2, (1...3).contains(first.count), first.first != "0",
              first.allSatisfy(\.isNumber), groups.dropFirst().allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isNumber) })
        else { return nil }
        let integer = sign + groups.joined()
        guard parts.count == 2 else { return integer }
        guard !parts[1].isEmpty && parts[1].allSatisfy(\.isNumber) else { return nil }
        return integer + "." + parts[1]
    }

    // Decimal(string:) accepts a valid prefix, so validate the whole field first.
    static func parse(_ raw: String, rate: Bool = false) -> Decimal? {
        guard let text = normalized(raw, rate: rate) else { return nil }
        let digits = text.prefix { $0 != "e" && $0 != "E" }.filter(\.isNumber)
            .trimmingCharacters(in: CharacterSet(charactersIn: "0"))
        guard digits.count <= 38, text.allSatisfy({ "0123456789+-.eE".contains($0) }),
              Double(text)?.isFinite == true, let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN else { return nil }
        return value
    }

    private static func shift(_ input: Decimal, by power: Int) -> Decimal? {
        var value = input
        var scaled = Decimal()
        guard NSDecimalMultiplyByPowerOf10(&scaled, &value, Int16(power), .plain) == .noError else { return nil }
        return scaled
    }

    static func sizes(_ text: String, from index: Int) -> [Row]? {
        guard units.indices.contains(index), let input = parse(text), input >= 0 else { return nil }
        var result: [Row] = []
        for i in units.indices {
            guard let scaled = shift(input, by: 3 * (index - i)) else { return nil }
            result.append(Row(label: names[i], value: scaled.description, unit: units[i]))
        }
        return result
    }

    static func percentages(_ text: String, rate: String) -> [Row]? {
        // Check the combined exponent explicitly. Foundation can otherwise
        // wrap a negative exponent below -128 into a very large positive one.
        guard var input = parse(text), let percent = parse(rate, rate: true), rates.contains(percent),
              var fraction = shift(percent, by: -2), (-128...127).contains(input.exponent + fraction.exponent)
        else { return nil }
        var amount = Decimal(), discounted = Decimal(), increased = Decimal()
        guard NSDecimalMultiply(&amount, &input, &fraction, .plain) == .noError,
              NSDecimalSubtract(&discounted, &input, &amount, .plain) == .noError,
              NSDecimalAdd(&increased, &input, &amount, .plain) == .noError,
              input - discounted == amount, increased - input == amount else { return nil }
        // Foundation sometimes returns .noError after dropping significant
        // digits. An exponent shift may also mean harmless trailing zeros.
        if amount != .zero, amount.exponent > input.exponent + fraction.exponent {
            var recovered = Decimal()
            guard NSDecimalDivide(&recovered, &amount, &fraction, .plain) == .noError,
                  recovered == input else { return nil }
        }
        let labels = ["\(percent) %", "Discounted", "Increased"]
        return zip(labels, [amount, discounted, increased]).map { Row(label: $0, value: $1.description) }
    }
}

private struct UtilityCalculator: View {
    let converting: Bool
    @State private var input: String
    @State private var unit = 2
    @State private var rate = "10"

    init(converting: Bool) {
        self.converting = converting
        _input = State(initialValue: converting ? "1024" : "200")
    }

    private var rows: [UtilityNumbers.Row]? {
        converting ? UtilityNumbers.sizes(input, from: unit) : UtilityNumbers.percentages(input, rate: rate)
    }

    private var invalidInput: String {
        if converting { return "Enter a nonnegative data size with up to 38 significant digits." }
        guard UtilityNumbers.parse(input) != nil, let percent = UtilityNumbers.parse(rate, rate: true),
              UtilityNumbers.rates.contains(percent) else {
            return "Check both numbers. The percentage must be between −10000 and 10000."
        }
        return "The result exceeds decimal precision. Try fewer significant digits or a smaller number."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    if converting {
                        Picker("Input unit", selection: $unit) {
                            ForEach(UtilityNumbers.units.indices, id: \.self) { i in
                                Text(UtilityNumbers.units[i]).tag(i)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    HStack(spacing: 16) {
                        VStack(alignment: .leading) {
                            let title = converting ? "Value in \(UtilityNumbers.units[unit])" : "Base value"
                            Text(title).font(.headline)
                            TextField(title, text: $input)
                        }
                        if !converting {
                            VStack(alignment: .leading) {
                                Text("Percentage").font(.headline)
                                HStack {
                                    TextField("Percentage", text: $rate)
                                    if !rate.contains("%") { Text("%").foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    Text(converting ? "1 KB = 1000 bytes. A single dot or comma marks decimals." :
                            "A single dot or comma marks decimals. Use spaces to group thousands.")
                        .foregroundStyle(.secondary)
                }
                .padding(10)
            }
            if let rows {
                GroupBox {
                    VStack(spacing: 10) {
                        ForEach(rows) { row in
                            if row.id != rows.first?.id { Divider() }
                            HStack(spacing: 10) {
                                Text(row.label).foregroundStyle(.secondary)
                                Spacer()
                                Text(row.value).font(.title3.monospacedDigit()).textSelection(.enabled)
                                if !row.unit.isEmpty {
                                    Text(row.unit).foregroundStyle(.secondary).frame(width: 24, alignment: .leading)
                                }
                                UtilityCopy(text: row.value, title: "Copy \(row.label) value", iconOnly: true)
                                    .buttonStyle(.borderless)
                                    .tint(.primary)
                            }
                        }
                    }
                    .padding(10)
                }
                HStack {
                    UtilityCopy(text: rows.map(\.line).joined(separator: "\n"), title: "Copy all")
                        .buttonStyle(.borderedProminent)
                    Button("Clear") { input = "" }
                }
                .controlSize(.large)
            } else if !input.isEmpty {
                Label(invalidInput, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                Button("Clear") { input = "" }
            }
        }
    }
}

// MARK: - Stopwatch and quiet countdown

// The two clocks survive navigation. Only the visible display requests refreshes.
// A monotonic instant also avoids drift across sleep or wall-clock adjustments.
@MainActor @Observable final class UtilityClock {
    static let watch = UtilityClock(countsDown: false)
    static let countdown = UtilityClock(countsDown: true)

    let countsDown: Bool
    var minutes = "5" { didSet { if minutes != oldValue { reset() } } }
    var seconds = "0" { didSet { if seconds != oldValue { reset() } } }
    private var started: ContinuousClock.Instant?
    private var accumulated = Duration.zero
    private(set) var laps: [Duration] = []

    init(countsDown: Bool) { self.countsDown = countsDown }

    var limit: Duration? {
        guard countsDown, let m = Int(minutes.trimmingCharacters(in: .whitespacesAndNewlines)),
              let s = Int(seconds.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...1440).contains(m), (0...59).contains(s),
              (1...86400).contains(m * 60 + s) else { return nil }
        return .seconds(m * 60 + s)
    }

    var valid: Bool { !countsDown || limit != nil }
    var running: Bool { started != nil && !finished }
    var finished: Bool { countsDown && limit == elapsed() }
    var paused: Bool { !running && !finished && accumulated > .zero }

    func elapsed(at now: ContinuousClock.Instant = .now) -> Duration {
        let value = accumulated + max(.zero, started?.duration(to: now) ?? .zero)
        return min(value, limit ?? value)
    }

    // A hidden countdown gets no display ticks. Its state still reflects the
    // deadline, and a delayed refresh must never pause a newly started timer.
    func finishIfDue(at now: ContinuousClock.Instant = .now) {
        guard started != nil, let limit, elapsed(at: now) == limit else { return }
        accumulated = limit
        started = nil
    }

    func toggle(at now: ContinuousClock.Instant = .now) {
        guard valid else { return }
        finishIfDue(at: now)
        if started != nil {
            accumulated = elapsed(at: now)
            started = nil
        } else {
            if limit == accumulated { reset() }
            started = now
        }
    }

    func reset() {
        started = nil
        accumulated = .zero
        laps.removeAll()
    }

    func lap(at now: ContinuousClock.Instant = .now) {
        let value = elapsed(at: now)
        guard !countsDown, value > (laps.last ?? .zero) else { return }
        laps.append(value)
    }

    func split(_ index: Int) -> Duration {
        laps[index] - (index > 0 ? laps[index - 1] : .zero)
    }

    // The total and the splits share the same displayed boundaries. Truncating
    // each raw split separately loses up to a hundredth on every lap.
    private static let step: Int64 = 10_000_000_000_000_000

    private static func displayed(_ duration: Duration, roundingUp: Bool = false) -> Duration {
        let (seconds, attoseconds) = duration.components
        let extra: Int64 = roundingUp && attoseconds % step != 0 ? 1 : 0
        return Duration(secondsComponent: seconds, attosecondsComponent: (attoseconds / step + extra) * step)
    }

    func displayedSplit(_ index: Int) -> Duration {
        Self.displayed(laps[index]) - (index == 0 ? .zero : Self.displayed(laps[index - 1]))
    }

    static func format(_ duration: Duration, roundingUp: Bool = false) -> String {
        let (seconds, attoseconds) = (roundingUp ? displayed(duration, roundingUp: true) : duration).components
        return String(format: "%02lld:%02lld:%02lld.%02lld", seconds / 3600, seconds / 60 % 60,
                      seconds % 60, attoseconds / step)
    }
}

private struct UtilityClockPanel: View {
    @Bindable var clock: UtilityClock

    private var status: String {
        if !clock.valid { return "Set a duration" }
        if clock.finished { return "Time’s up" }
        if clock.running { return "Running" }
        return clock.paused ? "Paused" : "Ready"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if clock.countsDown { settings.disabled(clock.running) }
            GroupBox {
                VStack(spacing: 12) {
                    Text(status)
                        .font(.headline)
                        .foregroundStyle(clock.finished ? Color.accentColor : .secondary)
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !clock.running)) { _ in
                        let elapsed = clock.elapsed()
                        let display = clock.limit.map { $0 - elapsed } ?? elapsed
                        let time = UtilityClock.format(display, roundingUp: clock.countsDown)
                        let progress = clock.limit.map { elapsed / $0 } ?? (elapsed / .seconds(60)).truncatingRemainder(dividingBy: 1)
                        VStack(spacing: 16) {
                            Text(clock.valid ? time : "--:--:--.--")
                                .font(.system(size: 74, weight: .semibold, design: .rounded).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.45)
                                .accessibilityLabel(clock.countsDown ? "Time remaining" : "Elapsed time")
                                .accessibilityValue(clock.valid ? time : "Invalid duration")
                            ProgressView(value: progress)
                                .accessibilityHidden(true)
                        }
                        .onChange(of: clock.limit == elapsed, initial: true) { _, expired in
                            if expired { clock.finishIfDue() }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(28)
            }
            HStack(spacing: 12) {
                Button {
                    clock.toggle()
                } label: {
                    let title = clock.running ? "Pause" : clock.paused ? "Resume" : clock.finished ? "Start again" : "Start"
                    Label(title, systemImage: clock.running ? "pause.fill" : "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!clock.valid)
                if !clock.countsDown {
                    Button {
                        clock.lap()
                    } label: {
                        Label("Lap", systemImage: "flag").frame(maxWidth: .infinity)
                    }
                    .disabled(!clock.running && clock.elapsed() == (clock.laps.last ?? .zero))
                }
                Button {
                    clock.reset()
                } label: {
                    Label("Reset", systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                }
            }
            .controlSize(.large)
            if !clock.laps.isEmpty {
                lapTable
            } else {
                Text(clock.countsDown ? "The countdown keeps running silently when you switch tools." :
                        "Use Lap to save a split. The stopwatch keeps running when you switch tools.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var settings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ForEach([1, 5, 10, 25], id: \.self) { minutes in
                        let selected = clock.limit == .seconds(minutes * 60)
                        Button {
                            clock.minutes = String(minutes)
                            clock.seconds = "0"
                            clock.reset()
                        } label: {
                            HStack {
                                if selected { Image(systemName: "checkmark") }
                                Text("\(minutes) min")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .tint(selected ? .accentColor : nil)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                HStack(spacing: 16) {
                    LabeledContent("Minutes") { TextField("Minutes", text: $clock.minutes) }
                    LabeledContent("Seconds") { TextField("Seconds", text: $clock.seconds) }
                }
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                if !clock.valid {
                    Text("Set a duration from 1 second to 24 hours. Seconds must be between 0 and 59.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
        }
    }

    private var lapTable: some View {
        let rows = clock.laps.indices.map { i in
            (number: i + 1, split: UtilityClock.format(clock.displayedSplit(i)), elapsed: UtilityClock.format(clock.laps[i]))
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Laps").font(.headline)
                Spacer()
                let lines = rows.map { "\($0.number)\t\($0.split)\t\($0.elapsed)" }
                UtilityCopy(text: (["Lap\tSplit\tElapsed"] + lines).joined(separator: "\n"), title: "Copy laps")
            }
            GroupBox {
                LazyVStack(spacing: 10) {
                    HStack(spacing: 24) {
                        Text("Lap").frame(maxWidth: .infinity, alignment: .leading)
                        Text("Split").frame(width: 110, alignment: .trailing)
                        Text("Elapsed").frame(width: 110, alignment: .trailing)
                    }
                    .foregroundStyle(.secondary)
                    ForEach(rows.reversed(), id: \.number) { row in
                        VStack(spacing: 10) {
                            Divider()
                            HStack(spacing: 24) {
                                Text("\(row.number)").frame(maxWidth: .infinity, alignment: .leading)
                                Text(row.split).frame(width: 110, alignment: .trailing)
                                Text(row.elapsed).frame(width: 110, alignment: .trailing)
                            }
                        }
                    }
                }
                .monospacedDigit()
                .textSelection(.enabled)
                .padding(10)
            }
        }
    }
}

// MARK: - Random picker

// Convert AppKit’s UTF-16-backed strings once per edit. Reusing the UTF-8
// buffer keeps SwiftUI binding comparisons cheap for long lists.
struct UtilityEditorBuffer: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    private(set) var text = ""

    mutating func replace(with value: String) -> Bool {
        var next = value
        next.makeContiguousUTF8()
        guard !text.utf8.elementsEqual(next.utf8) else { return false }
        text = next
        return true
    }
}

// Use a scrolling plain-text view for large lists. Keep copied characters
// verbatim and leave the selection alone while editing or composing text.
private struct UtilityTextArea: NSViewRepresentable {
    let title: String
    @Binding var text: String

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var buffer = UtilityEditorBuffer()
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            if buffer.replace(with: editor.string) { text.wrappedValue = buffer.text }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isRichText = false
        editor.importsGraphics = false
        editor.drawsBackground = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.textColor = .textColor
        editor.allowsUndo = true
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.setAccessibilityLabel(title)
        editor.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        if editor.isEditable != context.environment.isEnabled { editor.isEditable = context.environment.isEnabled }
        if context.coordinator.buffer.replace(with: text) { editor.string = text }
    }
}

private struct UtilityEditor: View {
    let title: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            UtilityTextArea(title: title, text: $text)
                .padding(6)
                .frame(height: 148)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        }
    }
}

struct UtilityChoices: Equatable {
    var text = ""
    var unique = false

    // A replacement may look identical but contain different Unicode bytes.
    // Refresh the draw so its copy action always uses the latest input.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.unique == rhs.unique && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    func options() async throws -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        text.enumerateLines { line, stop in
            if Task.isCancelled { stop = true; return }
            let choice = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !choice.isEmpty && (!unique || seen.insert(choice).inserted) {
                lines.append(choice)
            }
        }
        try Task.checkCancellation()
        return lines
    }

    // Sample row indices without replacement. Equal strings retain the weight
    // of their separate lines unless the user opts to ignore duplicates.
    static func draw(_ count: Int, from choices: [String]) -> [String] {
        let amount = max(0, min(count, choices.count, 100))
        var selected = Set<Int>()
        var result: [String] = []
        while result.count < amount {
            let index = Int.random(in: choices.indices)
            if selected.insert(index).inserted { result.append(choices[index]) }
        }
        return result
    }
}

private struct UtilityDrawPanel: View {
    @State private var input = UtilityChoices()
    @State private var choices: [String] = []
    @State private var count = 1
    @State private var results: [String] = []

    private var maximum: Int { max(1, min(100, choices.count)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            UtilityEditor(title: "Enter one choice per line", text: $input.text)
            HStack {
                Toggle("Ignore duplicate choices", isOn: $input.unique)
                Spacer()
                Text(choices.count == 1 ? "1 choice" : "\(choices.count) choices")
                    .foregroundStyle(.secondary)
            }
            GroupBox {
                HStack(spacing: 16) {
                    Text("Draw count")
                    Slider(value: Binding(get: { Double(min(count, maximum)) }, set: { count = Int($0) }),
                           in: 1...Double(max(2, maximum)), step: 1)
                        .accessibilityLabel("Draw count")
                    Stepper("\(count)", value: $count, in: 1...maximum)
                        .monospacedDigit()
                        .accessibilityLabel("Draw count")
                        .accessibilityValue(String(count))
                }
                .disabled(maximum < 2)
                .padding(10)
            }
            HStack {
                Button(results.isEmpty ? "Draw" : "Draw again", systemImage: "shuffle") {
                    results = UtilityChoices.draw(count, from: choices)
                }
                .buttonStyle(.borderedProminent)
                .disabled(choices.isEmpty)
                Button("Clear") { input.text = "" }.disabled(input.text.isEmpty)
            }
            .controlSize(.large)
            if !results.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(results.count == 1 ? "Selected choice" : "Selected choices").font(.headline)
                            Spacer()
                            UtilityCopy(text: results.joined(separator: "\n"))
                        }
                        ForEach(Array(results.enumerated()), id: \.offset) { i, result in
                            Divider()
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                if results.count > 1 {
                                    Text("\(i + 1)").foregroundStyle(.secondary).monospacedDigit()
                                }
                                Text(result).font(.title3).textSelection(.enabled)
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
        .onChange(of: count) { results = [] }
        .task(id: input) {
            results = []
            choices = []
            guard let lines = try? await input.options(), !Task.isCancelled else { return }
            choices = lines
            count = min(maximum, count)
        }
    }
}

// MARK: - Symbol library

struct UtilitySymbol: Identifiable {
    let glyph: String
    let name: String
    let code: String
    let group: String
    private let keywords: String
    var id: String { glyph }

    // Some Mac keys have Unicode names based on their shape. Let people
    // search for them by their everyday keyboard names as well.
    private static let keyNames = [
        "⌘": "command cmd", "⌥": "option alt", "⌃": "control ctrl",
        "⌫": "delete backspace", "⌦": "delete forward", "⎋": "escape esc", "⏎": "return enter"
    ]

    // Same group order, characters and search aliases as src/symbols.rs.
    static let groups: [(name: String, alias: String, symbols: String)] = [
        ("Arrows", "Šipky",
         "←↑→↓↔↕↖↗↘↙↚↛↜↝↞↟↠↡↢↣↤↥↦↧↩↪↫↬↭↮↯↰↱↲↳↴↵↶↷↸↹↺↻⇄⇅⇆⇇⇈" +
         "⇉⇊⇋⇌⇍⇎⇏⇐⇑⇒⇓⇔⇕⇖⇗⇘⇙⇚⇛⇜⇝⇞⇟⇠⇡⇢⇣⇤⇥⇦⇧⇨⇩⇪⇫⇬⇭⇮⇯⇰⇱⇲⇳⇴⇵⇶⇷⇸" +
         "⇹⇺⇻⇼⇽⇾⇿⟵⟶⟷⟸⟹⟺⟻⟼⟽⟾⟿➔➜➝➞➟➠➡➢➣➤➥➦➧➨➩➪➫➬➭➮➯➱➲➳➴➵➶➷➸➹" +
         "➺➻➼➽➾⬅⬆⬇⬈⬉⬊⬋⬌⬍⬎⬏⤴⤵⤶⤷⤸⤹⤺⤻"),
        ("Math", "Matematika",
         "+−×÷±∓=≠≈≉≡≢<>≤≥≦≧≪≫≺≻≼≽∝∞√∛∜∑∏∐∫∬∭∮∂∆∇∈∉∋∌∩∪⊂⊃⊄" +
         "⊆⊇⊊⊋⊌⊍⊎⊏⊐⊑⊒∧∨¬∀∃∄∅∖∠∡∢⊥∥≅≐≑≒≓≔≕≖≗≘≙≚≛≜≝≞≟∴∵∷∼∽∾∿" +
         "≀≁≂≃≄≆≇≊≋≌≍≎≏≣≨≩≬≭≮≯≰≱≲≳≴≵≶≷≸≹⊢⊣⊤⊦⊧⊨⊩⊪⊫⊬⊭⊮⊯⊕⊖⊗⊘⊙" +
         "⊚⊛⊜⊝⊞⊟⊠⊡⌈⌉⌊⌋⟨⟩∦ℵℶ%‰‱°′″‴"),
        ("Currency", "Měny",
         "$€£¥₽₩₹₺₴₡₦₱₪₫₭₮₲₵₸₼₾₿¢¤﷼৳₨ƒ₥₠₢₣₤₧₯₰₳₶₷₻"),
        ("Quotes", "Uvozovky",
         "“”„‟‘’‚‛«»‹›–—‒―…·•‣⁃∙⋅†‡§¶©®™℠⁂※⁎⁑⁓⁔⁕¡¿⁇⁈⁉‼‽.,;" +
         ":!?()[]{}/\\|~_^@#&*"),
        ("Stars", "Hvězdy",
         "★☆✦✧✩✪✫✬✭✮✯✰✱✲✳✴✵✶✷✸✹❂❉❋⚝✺✻✼✽❃❇❈✓✔☑✗✘✕✖☒☓✚✛✜✝✞✟✠" +
         "✡❌❎✅☐◉⦿♀♂⚥⚦⚧"),
        ("Shapes", "Tvary",
         "■□▪▫▬▭▮▯▲△▼▽▶▷◀◁◆◇◈◊○●◯◌◍◎◐◑◒◓◔◕◖◗◘◙◚◛◜◝◞◟◠◡◢◣◤◥" +
         "◦◧◨◩◪◫◬◭◮⬛⬜⬟⬢⬣⬤⬥⬦⬧⬨⬩⬪⬫⌂⏣"),
        ("Numbers", "Čísla",
         "½⅓⅔¼¾⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞⅐⅑⅒⅟⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ⁿ₀₁₂₃₄₅₆₇₈₉₊₋₌" +
         "₍₎①②③④⑤⑥⑦⑧⑨⑩⑪⑫⑬⑭⑮⑯⑰⑱⑲⑳⑴⑵⑶⑷⑸⑹⑺⑻⑼⑽⑾⑿⒀⒁⒂ⅰⅱⅲⅳⅴⅵⅶⅷⅸⅹⅪ" +
         "Ⅻ№℔℥"),
        ("Greek", "Řečtina",
         "ΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΣΤΥΦΧΨΩαβγδεζηθικλμνξοπρςστυφχψ" +
         "ωϑϒϖϰϱϵϕ"),
        ("Music", "Hudba",
         "♪♫♬♭♮♯⏏⏩⏪⏭⏮⏯⏸⏹⏺⏱⏲⏰⌛⌚♩"),
        ("Nature", "Příroda",
         "☀☁☂☃☄☾☽❄❅❆☔☕☘☠☢☣☮☯☺☻☹♨♻♼♽⚐⚑⚘⚙⚚⚛⚜⚠⚡⛄⛅⛆⛇⛈⛰⛱⛲⛳⛵⛺⛽"),
        ("Cards", "Karty",
         "♠♡♢♣♤♥♦♧♚♛♜♝♞♟♔♕♖♗♘♙☗☖⚀⚁⚂⚃⚄⚅"),
        ("Technical", "Technické",
         "⌘⌥⌦⌧⌫⌨⎋⏎⌃⌄⌅⌆⌇⌌⌍⌎⌏⌐⌑⌒⌓⌔⌕⌖⌗⌙⌠⌡⌢⌣⌤⍽␀␁␂␃␄␅␆␇␈␉␊␋␌␍␎␏" +
         "␐␑␒␓␔␕␖␗␘␙␚␛␜␝␞␟␠␡℀℁ℂ℃℄℅℆ℇ℈℉ℊℋℌℍℎℏℐℑℒℓℕ℗℘ℙℚℛℜℝ℞℟" +
         "℡℣ℤ℧ℨ℩Åℬ"),
    ]

    private static let catalog: [UtilitySymbol] = {
        guard let font = CTFontCreateUIFontForLanguage(.system, 22, nil) else { return [] }
        return groups.flatMap { group in
            group.symbols.unicodeScalars.compactMap { scalar -> UtilitySymbol? in
                let glyph = String(scalar)
                let face = CTFontCreateForString(font, glyph as CFString, CFRange(location: 0, length: glyph.utf16.count))
                let characters = Array(glyph.utf16)
                var ids = [CGGlyph](repeating: 0, count: characters.count)
                guard CTFontGetGlyphsForCharacters(face, characters, &ids, characters.count) else { return nil }
                let name = scalar.properties.name?.capitalized ?? glyph
                let terms = [group.name, group.alias, name, keyNames[glyph] ?? ""].joined(separator: " ")
                    .lowercased().replacingOccurrences(of: "-", with: " ")
                return UtilitySymbol(glyph: glyph, name: name, code: String(format: "U+%04X", scalar.value),
                                     group: group.name, keywords: " \(terms) ")
            }
        }
    }()

    static func search(_ query: String, group: String = "") async -> [UtilitySymbol] {
        // Pasted glyphs may carry a text or emoji presentation selector.
        let clean = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = String(clean.unicodeScalars.filter { $0 != "\u{FE0E}" && $0 != "\u{FE0F}" })
        let term = literal.lowercased()
        guard clean.isEmpty || !term.isEmpty else { return [] }
        let candidates = group.isEmpty ? catalog : catalog.filter { $0.group == group }
        if term.isEmpty { return candidates }
        if term.hasPrefix("u+") {
            let prefix = term.uppercased()
            return candidates.filter { $0.code.hasPrefix(prefix) }
        }
        let words = term.split { $0 == "-" || $0.isWhitespace }.map(String.init)
        let wholeWord = " \(term) "
        var exact: [Self] = [], named: [Self] = [], partial: [Self] = []
        for symbol in candidates {
            if symbol.glyph == literal { exact.append(symbol) }
            else if symbol.glyph.lowercased() == term || (words.count == 1 && symbol.keywords.contains(wholeWord)) {
                named.append(symbol)
            }
            else if !words.isEmpty && words.allSatisfy({ symbol.keywords.contains($0) }) { partial.append(symbol) }
        }
        return exact + named + partial
    }
}

private struct UtilitySymbolPanel: View {
    @State private var query = ""
    @State private var group = ""
    @State private var matches: [UtilitySymbol]?
    @State private var copied: UtilitySymbol?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                TextField("Search by symbol, name or U+ code", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                Picker("Category", selection: $group) {
                    Text("All categories").tag("")
                    ForEach(UtilitySymbol.groups.map(\.name), id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .labelsHidden()
                .frame(width: 158)
                Button("Clear") {
                    query = ""
                    group = ""
                }
                .disabled(query.isEmpty && group.isEmpty)
            }
            .controlSize(.large)
            if let matches {
                HStack {
                    Text(matches.count == 1 ? "1 symbol" : "\(matches.count) symbols")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let copied {
                        Label("Copied \(copied.glyph)   \(copied.name) · \(copied.code)", systemImage: "checkmark")
                            .lineLimit(1)
                    }
                }
                if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 6)], spacing: 6) {
                        ForEach(matches) { symbol in
                            Button {
                                Q.copy(symbol.glyph)
                                copied = symbol
                            } label: {
                                Group {
                                    if copied?.id == symbol.id {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    } else {
                                        Text(symbol.glyph).font(.system(size: 21)).lineLimit(1).minimumScaleFactor(0.6)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.bordered)
                            .help("\(symbol.name) · \(symbol.code)")
                            .accessibilityLabel("Copy \(symbol.name)")
                        }
                    }
                }
            } else {
                ProgressView("Loading symbols…")
            }
        }
        .task(id: [query, group]) {
            let results = await UtilitySymbol.search(query, group: group)
            if !Task.isCancelled { matches = results }
        }
        .task(id: copied?.id) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }
}

// MARK: - QR generation and PNG export

struct UtilityQR {
    let image: CGImage
    let png: Data
    let modules: Int
    // Upper bound at correction level M for a digits-only payload.
    static let maxBytes = 5596
    private static let context = CIContext(options: [.useSoftwareRenderer: true])

    // The expanded view uses whole display pixels per module, even on Retina
    // screens. Never interpolate a dense code to an arbitrary target width.
    func enlargedSide(displayScale: CGFloat) -> CGFloat {
        let scale = max(1, displayScale)
        let pixels = min(image.width, Int(555 * scale))
        return CGFloat((pixels / modules) * modules) / scale
    }

    static func render(_ input: String) async throws -> UtilityQR {
        try Task.checkCancellation()
        let tooLong = QError("This text is too long for one QR code. Try a shorter link or message.")
        guard input.utf8.count <= maxBytes else { throw tooLong }
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw QError("Enter a link or text.")
        }

        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(input.utf8)
        generator.correctionLevel = "M"
        guard let matrix = generator.outputImage else { throw tooLong }
        let failure = QError("Could not render the QR code.")
        guard let source = context.createCGImage(matrix, from: matrix.extent) else { throw failure }

        // Standard QR widths are 21 + 4n modules. Core Image normally supplies
        // a one-module margin. Extend it to four, preserving whole square pixels.
        let margin = source.width % 4 == 3 ? 3 : 4
        let modules = source.width + 2 * margin
        let scale = max(4, 1024 / modules)
        let size = modules * scale
        guard let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw failure }
        canvas.interpolationQuality = .none
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: size, height: size))
        canvas.draw(source, in: CGRect(x: margin * scale, y: margin * scale,
                                       width: source.width * scale, height: source.height * scale))
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let image = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw failure }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw QError("Could not encode the PNG.") }
        return UtilityQR(image: image, png: data as Data, modules: modules)
    }

    func save() async throws -> URL {
        try Task.checkCancellation()
        let url = try Q.uniqueOutput("QR code", ext: "png")
        try png.write(to: url, options: .withoutOverwriting)
        return url
    }
}

private struct UtilityQRPanel: View {
    @Environment(\.displayScale) private var displayScale
    // SwiftUI treats canonically equivalent String values as equal. Keep
    // exact byte identity in state so these edits invalidate the preview.
    @State private var input = UtilityEditorBuffer()
    @State private var code: UtilityQR?
    @State private var error: String?
    @State private var copied = false
    @State private var saving = false
    @State private var saved: URL?
    @State private var enlarged = false

    private func preview(_ code: UtilityQR) -> some View {
        let image = Image(decorative: code.image, scale: 1)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
        return Button {
            enlarged = true
        } label: {
            VStack(spacing: 8) {
                image.frame(width: 188, height: 188)
                Label("Enlarge", systemImage: "arrow.up.left.and.arrow.down.right")
                    .foregroundStyle(.tint)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Enlarge QR code")
        .popover(isPresented: $enlarged) {
            let side = code.enlargedSide(displayScale: displayScale)
            VStack(spacing: 12) {
                image.frame(width: side, height: side)
                HStack {
                    Text(verbatim: "\(code.image.width) × \(code.image.height) px")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { enlarged = false }.keyboardShortcut(.cancelAction)
                }
                .frame(width: side)
            }
            .padding(14)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                HStack(alignment: .center, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        UtilityEditor(title: "Link or text", text: Binding(
                            get: { input.text }, set: { _ = input.replace(with: $0) }
                        ))
                        Text("Your text stays on this Mac.").foregroundStyle(.secondary)
                    }
                    .disabled(saving)
                    if let code {
                        preview(code)
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "qrcode")
                                .font(.system(size: 58))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                                .frame(width: 188, height: 188)
                                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                            Text("Preview").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(10)
            }
            HStack {
                Button(saving ? "Saving…" : "Save PNG", systemImage: "square.and.arrow.down") {
                    saving = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(code == nil)
                Button(copied ? "Copied" : "Copy image", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    guard let code else { return }
                    let board = NSPasteboard.general
                    board.clearContents()
                    copied = board.setData(code.png, forType: .png)
                    error = copied ? nil : "Could not copy the image."
                }
                .disabled(code == nil)
                Button("Clear") { _ = input.replace(with: "") }.disabled(input.text.isEmpty)
            }
            .disabled(saving)
            .controlSize(.large)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if let saved { ResultFile(url: saved) }
        }
        .task(id: input) {
            enlarged = false
            code = nil
            error = nil
            copied = false
            saved = nil
            guard !input.text.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(160))
                let result = try await UtilityQR.render(input.text)
                try Task.checkCancellation()
                code = result
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .task(id: saving) {
            guard saving else { return }
            defer { saving = false }
            guard let code else { return }
            saved = nil
            error = nil
            do { saved = try await code.save() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}
