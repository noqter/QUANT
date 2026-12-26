import AppKit
import SwiftUI

// MARK: - Local transformations

enum QTextMode: String, Sendable {
    case upper = "UPPERCASE", lower = "lowercase", title = "Title Case"
    case unique = "Unique", trim = "Trim", sort = "Sort"
    case format = "Format", minify = "Minify"
    case encode = "Encode", decode = "Decode"
    case symbols = "With symbols", plain = "No symbols"
    case auto = "Auto", seconds = "Seconds", milliseconds = "Milliseconds"

    static func choices(_ id: String) -> [Self] {
        switch id {
        case "case": [.upper, .lower, .title]
        case "lines": [.unique, .trim, .sort]
        case "json": [.format, .minify]
        case "b64", "urlencode": [.encode, .decode]
        case "password": [.symbols, .plain]
        case "epoch": [.auto, .seconds, .milliseconds]
        default: []
        }
    }
}

enum QTextResult: Sendable {
    case text(String)
    case count(characters: Int, words: Int, lines: Int)
    case time(local: String, utc: String, seconds: Int64, milliseconds: Int64)

    var string: String {
        switch self {
        case let .text(value): return value
        case let .count(characters, words, lines):
            return [(characters, "character"), (words, "word"), (lines, "line")]
                .map { "\($0) \($1)" + ($0 == 1 ? "" : "s") }
                .joined(separator: " · ")
        case let .time(local, utc, seconds, _):
            return "\(local) · \(seconds) s\n\(utc)"
        }
    }
}

// Swift string equality treats composed and decomposed accents as equal. Compare
// the actual bytes, skipping a scan when SwiftUI reuses the same UTF-8 buffer.
private func sameTextBytes(_ lhs: String, _ rhs: String) -> Bool {
    var left = lhs, right = rhs
    return left.withUTF8 { a in
        right.withUTF8 { b in
            a.count == b.count && (a.baseAddress == b.baseAddress || a.elementsEqual(b))
        }
    }
}

struct QTextRequest: Equatable, Sendable {
    let id: String
    var input: String
    var mode: QTextMode { didSet { generation = 0 } }
    var amount: Int { didSet { generation = 0 } }
    var generation = 0

    init(_ id: String, _ input: String = "", mode: QTextMode? = nil, amount: Int? = nil) {
        self.id = id
        self.input = input
        self.mode = mode ?? QTextMode.choices(id).first ?? .auto
        self.amount = amount ?? (id == "password" ? 20 : 1)
    }

    var generator: Bool { id == "password" || id == "uuid" }
    var range: ClosedRange<Int> { id == "password" ? 8...256 : 1...100 }

    // Canonically equivalent strings can have different UTF-8 bytes and scalar counts.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.mode == rhs.mode && lhs.amount == rhs.amount &&
            lhs.generation == rhs.generation && sameTextBytes(lhs.input, rhs.input)
    }

    func convert(localTimeZone: TimeZone? = nil) throws -> QTextResult {
        try Task.checkCancellation()
        switch id {
        case "count":
            var characters = 0, words = 0, lines = input.isEmpty ? 0 : 1
            let lineBreaks = CharacterSet.newlines
            var betweenWords = true, previousCR = false
            for scalar in input.unicodeScalars {
                characters += 1
                if characters.isMultiple(of: 16_384) { try Task.checkCancellation() }
                let space = scalar.properties.isWhitespace
                // Count all the separators recognized by Clean lines. CRLF is one break.
                if space && lineBreaks.contains(scalar) && !(previousCR && scalar == "\n") { lines += 1 }
                previousCR = scalar == "\r"
                if !space && betweenWords { words += 1 }
                betweenWords = space
            }
            return .count(characters: characters, words: words, lines: lines)
        case "case":
            if mode == .upper { return .text(input.uppercased()) }
            // ICU handles context-sensitive mappings such as Greek final sigma.
            // Foundation stops at embedded NULs, so handle each run independently.
            let locale = Locale(identifier: "en_US_POSIX")
            let lowercase = input.utf8.contains(0)
                ? input.split(separator: "\0", omittingEmptySubsequences: false)
                    .map { String($0).lowercased(with: locale) }.joined(separator: "\0")
                : input.lowercased(with: locale)
            if mode == .lower { return .text(lowercase) }
            var first = true, result = ""
            for (index, character) in lowercase.enumerated() {
                if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
                if first && character.isLetter { result += String(character).capitalized }
                else { result.append(character) }
                if character != "'" && character != "’" {
                    first = !character.isLetter && !character.isNumber
                }
            }
            return .text(result)
        case "lines":
            var seen = Set<Data>()
            var lines: [String] = []
            for (index, part) in input.split(whereSeparator: \.isNewline).enumerated() {
                if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                // Use the same Unicode whitespace property as Word count. Foundation's
                // .whitespacesAndNewlines also strips the U+200B format character.
                let scalars = part.unicodeScalars.drop { $0.properties.isWhitespace }
                guard let last = scalars.lastIndex(where: { !$0.properties.isWhitespace }) else { continue }
                let line = String(scalars[...last])
                if mode != .unique || seen.insert(Data(line.utf8)).inserted { lines.append(line) }
            }
            if mode == .sort {
                var comparisons = 0
                try lines.sort {
                    comparisons += 1
                    if comparisons.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    return $0.utf8.lexicographicallyPrecedes($1.utf8)
                }
            }
            return .text(lines.joined(separator: "\n"))
        case "json":
            return .text(try json(pretty: mode == .format))
        case "b64":
            if mode == .encode { return .text(Data(input.utf8).base64EncodedString()) }
            // Wrapped Base64 normally consists entirely of ASCII. Strip its
            // whitespace bytes directly. For Unicode, ignore only whitespace
            // scalars so a combining mark on a space still fails validation.
            let source: Data
            if input.utf8.contains(where: { $0 >= 128 }) {
                source = Data(String(input.unicodeScalars.filter { !$0.properties.isWhitespace }).utf8)
            } else {
                source = Data(input.utf8.filter { $0 != 32 && !(9...13).contains($0) })
            }
            try Task.checkCancellation()
            // Foundation accepts some invalid padding. Match standard, canonical Base64.
            guard let data = Data(base64Encoded: source),
                  data.base64EncodedData() == source else {
                throw QError("Invalid Base64. Check the characters and the final = padding.")
            }
            // Do not discard an initial U+FEFF. Re-encoding must restore every byte.
            guard let text = String(validating: data, as: UTF8.self) else {
                throw QError("The decoded data is not UTF-8 text.")
            }
            return .text(text)
        case "urlencode":
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
            let result = mode == .decode ? input.removingPercentEncoding :
                input.addingPercentEncoding(withAllowedCharacters: allowed)
            guard let result else { throw QError("Check that each % has two hexadecimal digits and the data is UTF-8.") }
            return .text(result)
        case "password":
            guard range.contains(amount) else { throw QError("Choose a length from 8 to 256.") }
            var groups = ["abcdefghijkmnopqrstuvwxyz", "ABCDEFGHJKLMNPQRSTUVWXYZ", "23456789"]
            if mode == .symbols { groups.append("!@#$%&*-_+=?") }
            let alphabet = Array(groups.joined())
            var random = SystemRandomNumberGenerator()
            // Include every selected character class, then randomize all positions.
            var result = groups.compactMap { $0.randomElement(using: &random) }
            while result.count < amount {
                result.append(alphabet[Int.random(in: alphabet.indices, using: &random)])
            }
            result.shuffle(using: &random)
            return .text(String(result))
        case "uuid":
            guard range.contains(amount) else { throw QError("Choose a count from 1 to 100.") }
            return .text((0..<amount).map { _ in UUID().uuidString.lowercased() }.joined(separator: "\n"))
        case "epoch":
            return try time(in: localTimeZone ?? .current)
        default:
            throw QError("Choose a text tool.")
        }
    }

    // Validate with Foundation but change only whitespace in the original text.
    // Re-serializing a dictionary could reorder keys, drop duplicates or round numbers.
    private func json(pretty: Bool) throws -> String {
        let invalid = QError("Invalid JSON. Check the quotes, commas and brackets.")
        guard !input.utf8.contains(0) else { throw invalid }
        var result = String()
        result.reserveCapacity(input.utf8.count)
        var depth = 0, quoted = false, escaped = false
        var previous: Unicode.Scalar?
        var validation = "", number = ""
        // Foundation rejects some syntactically valid numbers beyond Double's range.
        // Validate those tokens separately and use a small number in its parser.
        let numberPattern = #/-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/#
        func finishNumber() throws {
            guard !number.isEmpty else { return }
            if number.utf8.count > 300 || number.contains("e") || number.contains("E") {
                guard number.wholeMatch(of: numberPattern) != nil else { throw invalid }
                validation.append("0")
            } else {
                validation += number
            }
            number.removeAll(keepingCapacity: true)
        }
        for (index, scalar) in input.unicodeScalars.enumerated() {
            if index.isMultiple(of: 16_384) { try Task.checkCancellation() }
            if quoted {
                result.unicodeScalars.append(scalar)
                validation.unicodeScalars.append(scalar)
                if escaped { escaped = false }
                else if scalar == "\\" { escaped = true }
                else if scalar == "\"" { quoted = false }
                continue
            }
            let numberPart = scalar == "e" || scalar == "E" || scalar == "." || scalar == "+"
            if ("0"..."9").contains(scalar) || scalar == "-" || (numberPart && !number.isEmpty) {
                number.unicodeScalars.append(scalar)
            } else {
                try finishNumber()
                validation.unicodeScalars.append(scalar)
            }
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" { continue }
            let opening = previous == "{" || previous == "["
            let closing = scalar == "}" || scalar == "]"
            if closing {
                // JSONSerialization also accepts a comma before a closing delimiter.
                guard depth > 0 else { throw invalid }
                if previous == "," { throw QError("Remove the trailing comma before the closing bracket or brace.") }
                depth -= 1
            }
            if pretty && ((closing && !opening) || (!closing && (opening || previous == ","))) {
                if result.utf8.count > 32 * 1_024 * 1_024 {
                    throw QError("The formatted result is too large. Try a smaller section or choose Minify.")
                }
                result.append("\n")
                result += String(repeating: "  ", count: depth)
            }
            result.unicodeScalars.append(scalar)
            if scalar == "{" || scalar == "[" {
                depth += 1
                guard depth <= 512 else { throw QError("This JSON is nested more than 512 levels deep.") }
            }
            if scalar == "\"" { quoted = true }
            if scalar == ":" && pretty { result.append(" ") }
            previous = scalar
        }
        try finishNumber()
        try Task.checkCancellation()
        do {
            _ = try JSONSerialization.jsonObject(with: Data(validation.utf8), options: [.fragmentsAllowed])
        } catch {
            throw invalid
        }
        return result
    }

    private func time(in localTimeZone: TimeZone) throws -> QTextResult {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.calendar = Calendar(identifier: .gregorian)
        // ISO 8601 uses the Gregorian calendar even before the 1582 transition.
        clock.gregorianStartDate = Date(timeIntervalSince1970: -100_000_000_000)
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.isLenient = false
        let seconds: Int64
        var fraction = ""
        if let number = text.wholeMatch(of: #/([+-]?)([0-9]+)(?:\.([0-9]+))?/#) {
            var whole = number.2
            fraction = String(number.3 ?? "")
            if mode == .milliseconds || (mode == .auto && whole.count > 10) {
                let ms = whole.suffix(3)
                fraction = String(repeating: "0", count: 3 - ms.count) + ms + fraction
                whole = whole.dropLast(ms.count)
            }
            guard let magnitude = Int64(whole.isEmpty ? "0" : whole) else {
                throw QError("This timestamp is out of range.")
            }
            if number.1 == "-" {
                // Floor instead of truncating towards zero, e.g. -0.125 = -1 + 0.875.
                // Compute the decimal complement without rounding through a Double.
                var digits = Array(fraction.utf8)
                let zero = UInt8(ascii: "0")
                if let last = digits.lastIndex(where: { $0 != zero }) {
                    seconds = -magnitude - 1
                    for i in 0...last {
                        digits[i] = zero + (i == last ? 10 : 9) - (digits[i] - zero)
                    }
                    fraction = String(decoding: digits, as: UTF8.self)
                } else {
                    seconds = -magnitude
                }
            } else {
                seconds = magnitude
            }
        } else if let value = text.wholeMatch(of: #/([0-9]{4}-[0-9]{2}-[0-9]{2})[Tt ]([0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]+))?([Zz]|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/#) {
            clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
            guard let date = clock.date(from: "\(value.1)T\(value.2)\(value.4.uppercased())") else {
                throw QError("Check the calendar date, time and time zone.")
            }
            seconds = Int64(date.timeIntervalSince1970)
            fraction = String(value.3 ?? "")
        } else {
            throw QError("Enter a Unix timestamp or an ISO 8601 date with a time zone, such as 2026-01-01T12:00:00Z.")
        }
        guard (-62_135_596_800...253_402_300_799).contains(seconds) else {
            throw QError("Choose a date between years 0001 and 9999. Check the timestamp unit.")
        }
        let milliseconds = seconds * 1_000 + (Int64((fraction.prefix(3) + "000").prefix(3)) ?? 0)
        // Use the existing millisecond, microsecond and nanosecond display widths for
        // short fractions. Keep every input digit at higher precision.
        if fraction.utf8.count <= 9 {
            fraction += String(repeating: "0", count: 9 - fraction.utf8.count)
            while fraction.hasSuffix("000") { fraction.removeLast(3) }
        }
        let suffix = fraction.isEmpty ? "" : "." + fraction
        let date = Date(timeIntervalSince1970: Double(seconds))
        clock.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let utc = clock.string(from: date) + suffix + "+00:00"
        clock.timeZone = localTimeZone
        clock.dateFormat = "dd.MM.yyyy HH:mm:ss"
        return .time(local: clock.string(from: date) + suffix, utc: utc, seconds: seconds, milliseconds: milliseconds)
    }
}

// MARK: - Quick tools

// AppKit lays out a whole paragraph at a time. Page unusually long lines
// (e.g. Base64) by grapheme boundaries, keeping the complete result for actions.
struct QTextOutput: Sendable {
    let value: QTextResult
    private var pages: [Range<String.Index>] = []

    static func hasLongLine(_ text: String) -> Bool {
        let lineLimit = 128 * 1_024
        guard text.utf8.count > lineLimit else { return false }
        var length = 0
        for byte in text.utf8 {
            length = (byte == 10 || byte == 13) ? 0 : length + 1
            if length > lineLimit { return true }
        }
        return false
    }

    init(_ value: QTextResult) throws {
        self.value = value
        guard case let .text(text) = value, Self.hasLongLine(text) else { return }
        var start = text.startIndex
        while start < text.endIndex {
            try Task.checkCancellation()
            let end = text.index(start, offsetBy: 16_384, limitedBy: text.endIndex) ?? text.endIndex
            pages.append(start..<end)
            start = end
        }
    }

    var pageCount: Int { max(1, pages.count) }

    func text(on page: Int) -> String {
        let text = value.string
        guard !pages.isEmpty else { return text }
        return String(text[pages[min(max(page, 0), pages.count - 1)]])
    }
}

private actor QTextWorker {
    func run(_ request: QTextRequest) throws -> QTextOutput { try QTextOutput(request.convert()) }
}

struct TextPanel: View {
    let id: String
    @State private var request: QTextRequest
    @State private var worker = QTextWorker()
    @State private var result: QTextOutput?
    @State private var page = 0
    @State private var error: String?
    @State private var busy = false
    @State private var emptyClipboard = false
    @State private var fullInput = false
    @State private var revealPassword = false

    init(id: String) {
        self.id = id
        let input = id == "epoch" ? String(Int(Date().timeIntervalSince1970)) : ""
        _request = State(initialValue: QTextRequest(id, input))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    let modes = QTextMode.choices(id)
                    if !modes.isEmpty {
                        Picker(id == "epoch" ? "Timestamp unit" : "Operation", selection: $request.mode) {
                            ForEach(modes, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    if request.generator { generator } else { editor }
                }
                .padding(10)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let result {
                resultBox(result).disabled(busy)
            } else if busy {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: request) { [request] in
            emptyClipboard = false
            revealPassword = false
            error = nil
            guard request.generator ? request.generation > 0 : (id == "count" || !request.input.isEmpty) else {
                result = nil
                busy = false
                return
            }
            let coalesceEdits = busy && request.input.utf8.count > 16_384
            busy = true
            do {
                if coalesceEdits { try await Task.sleep(for: .milliseconds(75)) }
                let value = try await worker.run(request)
                try Task.checkCancellation()
                page = 0
                result = value
            } catch {
                if Task.isCancelled { return }
                result = nil
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func replaceInput(_ text: String) {
        fullInput = false
        emptyClipboard = false
        request.input = text
    }

    @ViewBuilder private var editor: some View {
        let longLine = id != "epoch" && QTextOutput.hasLongLine(request.input)
        let preview = longLine && !fullInput
        HStack {
            Text(id == "epoch" ? "Timestamp or date" : (preview ? "Input preview" : "Input")).font(.headline)
            Spacer()
            if longLine {
                Button(fullInput ? "Show preview" : "Edit full text", systemImage: fullInput ? "eye" : "pencil") {
                    fullInput.toggle()
                }
            }
            if id == "epoch" {
                Button("Now", systemImage: "clock") {
                    let scale = request.mode == .milliseconds ? 1_000.0 : 1.0
                    replaceInput(String(Int64(Date().timeIntervalSince1970 * scale)))
                }
            }
            Button("Paste", systemImage: "doc.on.clipboard") {
                if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                    replaceInput(text)
                } else {
                    emptyClipboard = true
                }
            }
            .help("Replace the input with text from the clipboard")
            Button("Clear") { replaceInput("") }
            .disabled(request.input.isEmpty && !emptyClipboard)
        }
        if id == "epoch" {
            TextField("Unix time or 2026-01-01T12:00:00Z", text: $request.input)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .controlSize(.large)
        } else {
            QTextEditor(text: Binding(get: { request.input }, set: { text in
                // Keep the live editor open during incremental typing.
                fullInput = abs(text.utf8.count - request.input.utf8.count) < 4_096
                request.input = text
            }), editable: true, preview: preview)
                .frame(height: id == "count" ? 205 : 135)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                .overlay(alignment: .topLeading) {
                    if request.input.isEmpty {
                        Text(id == "json" ? "Type or paste JSON…" : "Type or paste text…")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .allowsHitTesting(false)
                    }
                }
            if preview {
                Text("Showing the beginning of the text. All \(request.input.utf8.count) bytes are included.")
                    .foregroundStyle(.secondary)
            }
        }
        if emptyClipboard {
            Text("The clipboard has no text to paste.").foregroundStyle(.secondary)
        } else if let hint {
            Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hint: String? {
        switch id {
        case "count":
            "Characters count Unicode code points, including spaces and line endings."
        case "epoch" where request.mode == .auto:
            "Auto uses milliseconds for more than 10 digits before the decimal point. Include a time zone with ISO 8601 dates."
        case "epoch":
            "Use a decimal point for fractions. Include a time zone with ISO 8601 dates."
        case "lines":
            "All modes trim whitespace and remove blank lines. Unique keeps the first copy."
        case "urlencode":
            "Enter a URL component. Spaces use %20. Decoding keeps plus signs intact."
        case "b64" where request.mode == .decode:
            "Line breaks and whitespace in Base64 are ignored."
        case "json":
            "Formatting preserves key order and number precision."
        default: nil
        }
    }

    @ViewBuilder private var generator: some View {
        let title = id == "password" ? "Length" : "Count"
        HStack(spacing: 12) {
            Text(title).font(.headline)
            Slider(value: Binding(get: { Double(request.amount) }, set: { request.amount = Int($0.rounded()) }),
                   in: Double(request.range.lowerBound)...Double(request.range.upperBound), step: 1)
                .accessibilityLabel(title)
                .accessibilityValue(String(request.amount))
            Text(String(request.amount)).monospacedDigit().frame(minWidth: 30, alignment: .trailing)
            Stepper(title, value: $request.amount, in: request.range).labelsHidden()
        }
        Text(id == "password" ? "Uses upper and lower case letters and digits 2–9. Omits easily confused characters."
                              : "Generates random version 4 UUIDs, one per line.")
            .foregroundStyle(.secondary)
        HStack {
            Button("Generate", systemImage: "arrow.triangle.2.circlepath") { request.generation += 1 }
                .buttonStyle(.borderedProminent)
            Button("Clear") { request.generation = 0 }
                .disabled(request.generation == 0)
            Spacer()
        }
    }

    private func resultBox(_ output: QTextOutput) -> some View {
        let value = output.value
        return GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Result").font(.headline)
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    if id == "password" {
                        Button(revealPassword ? "Hide" : "Show", systemImage: revealPassword ? "eye.slash" : "eye") {
                            revealPassword.toggle()
                        }
                    } else if id == "urlencode" || id == "b64" {
                        Button("Reverse", systemImage: "arrow.up.arrow.down") {
                            replaceInput(value.string)
                            request.mode = request.mode == .decode ? .encode : .decode
                        }
                        .help("Use the result as input and switch direction")
                        .disabled(value.string.isEmpty)
                    } else if id == "lines" || id == "case" || id == "json" {
                        Button("Use as input", systemImage: "arrow.up") { replaceInput(value.string) }
                            .disabled(value.string.isEmpty)
                    }
                    QTextCopy(text: value.string, copyAll: output.pageCount > 1).buttonStyle(.borderedProminent)
                }
                switch value {
                case let .count(characters, words, lines):
                    HStack {
                        metric("Characters", characters)
                        Divider()
                        metric("Words", words)
                        Divider()
                        metric("Lines", lines)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                case let .time(local, utc, seconds, milliseconds):
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        timeRow("Local time", local)
                        timeRow("UTC", utc)
                        timeRow("Whole seconds", String(seconds))
                        timeRow("Whole milliseconds", String(milliseconds))
                    }
                case let .text(text):
                    if id == "password" {
                        if revealPassword {
                            Text(verbatim: text).font(.title3.monospaced()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true).privacySensitive()
                        } else {
                            Text("••••••••••••••••").font(.title3.monospaced()).accessibilityLabel("Password hidden")
                        }
                    } else if text.isEmpty {
                        Text("The result is empty.").foregroundStyle(.secondary)
                    } else {
                        QTextEditor(text: .constant(output.text(on: page)), editable: false)
                            .id(page)
                            .frame(height: id == "uuid" && request.amount == 1 ? 36 : 160)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                        if output.pageCount > 1 {
                            HStack {
                                Text("Page \(page + 1) of \(output.pageCount)").monospacedDigit()
                                Button("Previous page", systemImage: "chevron.left") { page -= 1 }
                                    .disabled(page == 0)
                                Slider(value: Binding(get: { Double(page) }, set: { page = Int($0.rounded()) }),
                                       in: 0...Double(output.pageCount - 1), step: 1)
                                    .accessibilityLabel("Result page")
                                    .accessibilityValue(String(page + 1))
                                    .frame(maxWidth: 140)
                                Button("Next page", systemImage: "chevron.right") { page += 1 }
                                    .disabled(page + 1 >= output.pageCount)
                                Spacer()
                                Text("Actions use the full result.").foregroundStyle(.secondary)
                            }
                            .labelStyle(.iconOnly)
                        }
                    }
                }
            }
            .padding(10)
        }
    }

    private func metric(_ name: String, _ amount: Int) -> some View {
        VStack(spacing: 4) {
            Text(amount, format: .number).font(.title.monospacedDigit().weight(.medium))
            Text(name).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func timeRow(_ title: String, _ text: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: text).font(.body.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            QTextCopy(text: text, detail: title)
        }
    }
}

private struct QTextCopy: View {
    let text: String
    var detail: String?
    var copyAll = false
    @State private var copied = false

    var body: some View {
        let action = copyAll ? "Copy full result" : "Copy " + (detail ?? "result")
        Button {
            Q.copy(text)
            copied = true
        } label: {
            let item = Label(copied ? "Copied" : (copyAll ? "Copy all" : "Copy"),
                             systemImage: copied ? "checkmark" : "doc.on.doc")
            if detail == nil { item } else { item.labelStyle(.iconOnly) }
        }
        .disabled(text.isEmpty)
        .help(copied ? "Copied" : action)
        .accessibilityLabel(copied ? "Copied" : action)
        .onChange(of: text) { copied = false }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

// Plain NSTextView keeps smart quotes and automatic substitutions out of JSON and encodings.
private struct QTextEditor: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    var preview = false
    @Environment(\.isEnabled) private var isEnabled

    final class Coordinator: NSObject, NSTextViewDelegate {
        var current = ""
        var binding: Binding<String>
        init(_ value: Binding<String>) { binding = value }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, editor.isEditable else { return }
            // Snapshot once per edit rather than bridging AppKit's entire
            // UTF-16 buffer on each SwiftUI state update.
            current = editor.string
            current.makeContiguousUTF8()
            binding.wrappedValue = current
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isRichText = false
        editor.drawsBackground = false
        editor.isEditable = editable
        editor.isSelectable = true
        editor.allowsUndo = editable
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 7, height: 8)
        editor.setAccessibilityLabel(editable ? "Input" : "Result")
        if editable { editor.delegate = context.coordinator }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.binding = $text
        guard let editor = scroll.documentView as? NSTextView else { return }
        editor.isEditable = editable && !preview
        editor.isSelectable = isEnabled
        let displayed = preview ? String(text.prefix(2_048)) : text
        guard !sameTextBytes(context.coordinator.current, displayed) else { return }
        context.coordinator.current = displayed
        editor.string = displayed
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        // Moving the viewport directly avoids laying out the entire document.
        scroll.contentView.scroll(to: .zero)
    }
}
