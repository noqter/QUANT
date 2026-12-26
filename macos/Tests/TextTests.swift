import Foundation

// Compile with Shared.swift and TextTools.swift. No windows, clipboard or files are used.
@main
enum TextTests {
    static func main() async throws {
        func expect(_ request: QTextRequest, _ expected: String, line: Int = #line) throws {
            let actual = try request.convert().string
            guard actual.utf8.elementsEqual(expected.utf8) else {
                throw QError("Text test \(line) expected \(expected.prefix(140).debugDescription), received \(actual.prefix(140).debugDescription)")
            }
        }
        func reject(_ request: QTextRequest, line: Int = #line) throws {
            do {
                _ = try request.convert()
            } catch let error as QError where !error.message.isEmpty {
                return
            }
            throw QError("Text test \(line) accepted invalid \(request.id) input.")
        }
        func timestamp(_ input: String, _ mode: QTextMode = .auto, _ seconds: Int64, _ millis: Int64, _ utc: String,
                       line: Int = #line) throws {
            let value = try QTextRequest("epoch", input, mode: mode).convert()
            guard case let .time(local, iso, s, ms) = value, !local.isEmpty, iso == utc, s == seconds, ms == millis else {
                throw QError("Text test \(line) produced the wrong timestamp for \(input).")
            }
        }

        try expect(QTextRequest("count"), "0 characters · 0 words · 0 lines")
        try expect(QTextRequest("count", "a b"), "3 characters · 2 words · 1 line")
        try expect(QTextRequest("count", "a\r\né\u{2009}€\n"), "7 characters · 3 words · 3 lines")
        try expect(QTextRequest("count", "e\u{301}"), "2 characters · 1 word · 1 line")
        try expect(QTextRequest("count", "x"), "1 character · 1 word · 1 line")
        let breaks = "A\rB\r\nC\nD\u{85}E\u{2028}F\u{2029}G\u{0B}H\u{0C}I"
        try expect(QTextRequest("count", breaks), "18 characters · 9 words · 9 lines")
        try expect(QTextRequest("count", "👨‍👩‍👧‍👦   e\u{301}  é "), "16 characters · 3 words · 1 line")
        try expect(QTextRequest("count", "\r\r\n\u{2028}"), "4 characters · 0 words · 4 lines")
        try expect(QTextRequest("count", String(repeating: "α β\r\n", count: 5_000)),
                   "25000 characters · 10000 words · 5001 lines")
        guard QTextRequest("count", "é") != QTextRequest("count", "e\u{301}") else {
            throw QError("Editing Unicode normalization must refresh the result.")
        }
        let corpus = String(repeating: "Cafe\u{301} 東京 ΟΔΟΣ & 👩‍💻\r\n", count: 6_000)
        try expect(QTextRequest("count", corpus), "126000 characters · 30000 words · 6001 lines")
        guard QTextRequest("count", corpus) == QTextRequest("count", String(decoding: corpus.utf8, as: UTF8.self)),
              QTextRequest("count", corpus + "é") != QTextRequest("count", corpus + "e\u{301}") else {
            throw QError("Large text requests must compare exact input bytes.")
        }
        try expect(QTextRequest("case", "Straße"), "STRASSE")
        try expect(QTextRequest("case", "ÉTÉ", mode: .lower), "été")
        try expect(QTextRequest("case", "don't STOP, it’s 'fine'", mode: .title), "Don't Stop, It’s 'Fine'")
        try expect(QTextRequest("case", "ΟΣ ΟΣΙΣ\0ΤΈΛΟΣ\0\0", mode: .lower), "ος οσις\0τέλος\0\0")
        try expect(QTextRequest("case", "ǆungla, ΟΔΟΣ και ΤΕΛΟΣ", mode: .title), "ǅungla, Οδος Και Τελος")
        try expect(QTextRequest("case", "e\u{301}té_à-la-MODE", mode: .title), "E\u{301}té_À-La-Mode")
        try expect(QTextRequest("lines", " a\nb\na \r\n \n c "), "a\nb\nc")
        try expect(QTextRequest("lines", " c \r\na\n\n a \r\n", mode: .trim), "c\na\na")
        try expect(QTextRequest("lines", " c \r\na\n\n a \r\n", mode: .sort), "a\na\nc")
        try expect(QTextRequest("lines", breaks, mode: .trim), "A\nB\nC\nD\nE\nF\nG\nH\nI")
        let marked = "\u{200B}x\u{200B}"
        try expect(QTextRequest("lines", "\u{00A0}x \n\u{3000}\(marked)\t\nx\n\(marked)"), "x\n\(marked)")
        try expect(QTextRequest("lines", "é\ne\u{301}\né"), "é\ne\u{301}")
        try expect(QTextRequest("lines", "Z\nĦ\ne\u{301}\né\nA\nß\nZ", mode: .sort), "A\nZ\nZ\ne\u{301}\nß\né\nĦ")
        try expect(QTextRequest("lines", "\u{2009}\n\t \r\n"), "")
        let log = (10_000..<16_000).map { "測試 session-\($0)" }
        try expect(QTextRequest("lines", log.reversed().joined(separator: "\r\n"), mode: .sort),
                   log.joined(separator: "\n"))
        print("count, case and lines passed mixed line breaks, Unicode mappings and exact deduplication.")

        try expect(QTextRequest("json", " [7] ", mode: .minify), "[7]")
        try expect(QTextRequest("json", #"{"b":[1,{}],"a":null}"#),
                   "{\n  \"b\": [\n    1,\n    {}\n  ],\n  \"a\": null\n}")
        let json = #"{"b": 12345678901234567890123, "a": [ ], "c": "x\" { : , y", "a": -0.5100e+12}"#
        let compact = #"{"b":12345678901234567890123,"a":[],"c":"x\" { : , y","a":-0.5100e+12}"#
        try expect(QTextRequest("json", json, mode: .minify), compact)
        let tricky = #"{"z":["🦊",true,false,null,"\\","\"","a\\\"b",{},[],"\uD83C\uDF3B"]}"#
        let pretty = try QTextRequest("json", tricky).convert().string
        try expect(QTextRequest("json", pretty, mode: .minify), tricky)
        try expect(QTextRequest("json", " \nfalse \n"), "false")
        let largeNumbers = "[1.0e9999,-1e-500," + String(repeating: "8", count: 600) + "]"
        try expect(QTextRequest("json", largeNumbers, mode: .minify), largeNumbers)
        let row = #"{"size":9007199254740993,"size":-0.00E+04,"emoji":"\uD83D\uDC69","escaped":"1e9999, ] \t \\"}"#
        let records = "[" + Array(repeating: row, count: 256).joined(separator: ",") + "]"
        let expanded = try QTextRequest("json", records).convert().string
        try expect(QTextRequest("json", expanded, mode: .minify), records)
        try expect(QTextRequest("json", expanded), expanded)
        try reject(QTextRequest("json", String(repeating: "[", count: 513) + String(repeating: "]", count: 513)))
        for text in [#"{"a":1,}"#, "[1, ]", "[1 2]", "01", "{", "tru", "[] []", #""\q""#,
                     "\0[\0]", "1e10.3", "-01e10", "[0.5e]", "2e--1", "[-,1]", "[null,\n ]",
                     "true false", "[NaN]", "[+1e38]", #""\ud800""#, #""\udc80""#, "[]\u{00A0}"] {
            try reject(QTextRequest("json", text))
            try reject(QTextRequest("json", text, mode: .minify))
        }
        print("json passed 256 nested records, repeated keys, escaped text, large numbers and malformed input.")

        try expect(QTextRequest("b64", "YQ==", mode: .decode), "a")
        try expect(QTextRequest("b64", " aGVs\r\nbG8=\n", mode: .decode), "hello")
        try expect(QTextRequest("b64", "\tY\u{0B}Q\u{0C}=\r=\n", mode: .decode), "a")
        try expect(QTextRequest("b64", "\u{00A0}Y\u{2009}Q\u{2028}=\u{3000}=", mode: .decode), "a")
        let wrapped = Data(corpus.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        try expect(QTextRequest("b64", wrapped, mode: .decode), corpus)
        try reject(QTextRequest("b64", wrapped + "!", mode: .decode))
        for (text, encoded) in [("", ""), ("f", "Zg=="), ("fo", "Zm8="), ("foo", "Zm9v"),
                                ("foobar", "Zm9vYmFy"), ("\u{FEFF}©\u{FEFF}", "77u/wqnvu78="),
                                ("\u{FEFF}\u{FEFF}x\0w", "77u/77u/eAB3"), ("x\0y\r\n💠", "eAB5DQrwn5Kg")] {
            try expect(QTextRequest("b64", text), encoded)
            try expect(QTextRequest("b64", encoded, mode: .decode), text)
        }
        for text in ["??", "YQ", "YW==", "====", "/w==", "YQ===", "TQ==YWJj", "4ICA", "7aCA", "wK8=",
                     "YQ== \u{301}", "YQ==\u{2009}\u{301}"] {
            try reject(QTextRequest("b64", text, mode: .decode))
        }
        try expect(QTextRequest("urlencode", "x& y"), "x%26%20y")
        try expect(QTextRequest("urlencode", "AZ09-_.!~*'()+/%"), "AZ09-_.!~*'()%2B%2F%25")
        try expect(QTextRequest("urlencode", "a+b%20c", mode: .decode), "a+b c")
        try expect(QTextRequest("urlencode", "%25%32%30", mode: .decode), "%20")
        let component = "€ /?💠é e\u{301}+@#"
        let escaped = "%E2%82%AC%20%2F%3F%F0%9F%92%A0%C3%A9%20e%CC%81%2B%40%23"
        try expect(QTextRequest("urlencode", component), escaped)
        try expect(QTextRequest("urlencode", escaped.lowercased(), mode: .decode), component)
        for text in ["%FF", "%G0", "%", "%0", "%ED%A0%80", "%F4%90%80%80", "%C0%AF", "%00%89"] {
            try reject(QTextRequest("urlencode", text, mode: .decode))
        }
        for id in ["b64", "urlencode"] {
            let utf8 = "Pokémon 🦊\n漢字 e\u{301} + & %"
            let encoded = try QTextRequest(id, utf8).convert().string
            try expect(QTextRequest(id, encoded, mode: .decode), utf8)
        }
        print("b64 and urlencode passed known byte vectors, Unicode round trips and malformed UTF-8.")

        // Long, wrapped documents stay intact. Only exceptionally long lines
        // require pages, which must keep whole graphemes and full action data.
        let document = try QTextOutput(.text(corpus))
        guard document.pageCount == 1, document.text(on: 0).utf8.elementsEqual(corpus.utf8) else {
            throw QError("An ordinary multiline document should scroll as one result.")
        }
        let wide = String(repeating: "e\u{301}👩‍💻🇩🇪🦊東京a", count: 8_000)
        let sections = try QTextOutput(.text(wide))
        let pieces = (0..<sections.pageCount).map { sections.text(on: $0) }
        guard QTextOutput.hasLongLine("Header\n" + wide + "\nFooter"), pieces.count > 1,
              pieces.joined().utf8.elementsEqual(wide.utf8),
              pieces.reduce(0, { $0 + $1.count }) == wide.count else {
            throw QError("The preview split a grapheme or lost text at a page boundary.")
        }
        for id in ["b64", "urlencode"] {
            let result = try QTextOutput(QTextRequest(id, corpus).convert())
            guard result.pageCount > 1, result.text(on: 0).utf8.count < result.value.string.utf8.count else {
                throw QError("The preview should bound the layout of a long encoded line.")
            }
            try expect(QTextRequest(id, result.value.string, mode: .decode), corpus)
        }
        print("Large text passed exact comparison, wrapped Base64, grapheme-safe paging and full reverse conversion.")

        let groups = ["abcdefghijkmnopqrstuvwxyz", "ABCDEFGHJKLMNPQRSTUVWXYZ", "23456789", "!@#$%&*-_+=?"]
        for mode in [QTextMode.symbols, .plain] {
            let classes = groups.prefix(mode == .symbols ? 4 : 3)
            let alphabet = Set(classes.joined())
            for length in 8...256 {
                let password = try QTextRequest("password", mode: mode, amount: length).convert().string
                let used = Set(password)
                guard password.count == length, used.isSubset(of: alphabet),
                      classes.allSatisfy({ !used.isDisjoint(with: $0) }) else {
                    throw QError("Password length or character classes did not match the settings.")
                }
            }
        }
        for n in [7, 257] { try reject(QTextRequest("password", amount: n)) }
        var generator = QTextRequest("password")
        guard generator.amount == 20, generator.mode == .symbols else { throw QError("Wrong default password settings.") }
        generator.generation = 1
        generator.amount = 22
        guard generator.generation == 0 else { throw QError("Length changes must clear the old password.") }
        generator.generation = 1
        generator.mode = .plain
        guard generator.generation == 0 else { throw QError("Mode changes must clear the old password.") }
        for n in [0, 101] { try reject(QTextRequest("uuid", amount: n)) }
        var identifiers = Set<UUID>()
        for count in [1, 3, 32, 99, 100] {
            let uuids = try QTextRequest("uuid", amount: count).convert().string.components(separatedBy: "\n")
            guard uuids.count == count else { throw QError("Wrong UUID count or extra blank lines.") }
            for text in uuids {
                guard let parsed = UUID(uuidString: text), parsed.uuidString.lowercased() == text,
                      parsed.uuid.6 >> 4 == 4, parsed.uuid.8 >> 6 == 2, identifiers.insert(parsed).inserted else {
                    throw QError("Invalid or repeated version 4 UUID.")
                }
            }
        }
        print("password and uuid passed 498 class and length checks and 235 distinct UUID v4 values.")

        try timestamp("0", .auto, 0, 0, "1970-01-01T00:00:00+00:00")
        try timestamp(" 1700000000\n", .auto, 1_700_000_000, 1_700_000_000_000, "2023-11-14T22:13:20+00:00")
        try timestamp("1700000000123", .auto, 1_700_000_000, 1_700_000_000_123, "2023-11-14T22:13:20.123+00:00")
        try timestamp("-1", .milliseconds, -1, -1, "1969-12-31T23:59:59.999+00:00")
        try timestamp("-1", .seconds, -1, -1_000, "1969-12-31T23:59:59+00:00")
        try timestamp("0001-01-01T00:00:00Z", .auto, -62_135_596_800, -62_135_596_800_000, "0001-01-01T00:00:00+00:00")
        try timestamp("1582-10-10T00:00:00Z", .auto, -12_219_724_800, -12_219_724_800_000, "1582-10-10T00:00:00+00:00")
        try timestamp("1970-01-01T01:00:00.123400+01:00", .auto, 0, 123, "1970-01-01T00:00:00.123400+00:00")
        try timestamp("1969-12-31T23:59:59.999999999Z", .auto, -1, -1, "1969-12-31T23:59:59.999999999+00:00")
        try timestamp("2024-02-29T23:59:59.123456789012+05:45", .auto, 1_709_230_499, 1_709_230_499_123,
                      "2024-02-29T18:14:59.123456789012+00:00")
        try timestamp("2147483648", .auto, 2_147_483_648, 2_147_483_648_000, "2038-01-19T03:14:08+00:00")
        try timestamp("253402300799.999999999", .seconds, 253_402_300_799, 253_402_300_799_999,
                      "9999-12-31T23:59:59.999999999+00:00")
        try timestamp("1704067200000.001", .auto, 1_704_067_200, 1_704_067_200_000, "2024-01-01T00:00:00.000001+00:00")
        try timestamp("-0.000000000001", .seconds, -1, -1, "1969-12-31T23:59:59.999999999999+00:00")
        try timestamp("-1000.000", .milliseconds, -1, -1000, "1969-12-31T23:59:59+00:00")
        try timestamp("-1000.125", .milliseconds, -2, -1001, "1969-12-31T23:59:58.999875+00:00")
        try timestamp("-0.5", .auto, -1, -500, "1969-12-31T23:59:59.500+00:00")
        guard let berlin = TimeZone(identifier: "Europe/Berlin") else { throw QError("Missing test time zone.") }
        for (input, expected) in [("1711846799.9999", "31.03.2024 01:59:59.999900"),
                                  ("1711846800", "31.03.2024 03:00:00")] {
            guard case let .time(local, _, _, _) = try QTextRequest("epoch", input).convert(localTimeZone: berlin),
                  local == expected else { throw QError("Local time lost precision or ignored daylight saving.") }
        }
        for bad in ["?", "2026-02-29T00:00:00Z", "2024-01-01T00:00:00", "2024-01-01T00:00:00Z extra",
                    "2024-01-01T00:00:00+24:00", ".", "1.0.0", "3.", "NaN", "--0.123", "1e2",
                    "99999999999999999999", String(Int64.min), String(Int64.max)] {
            try reject(QTextRequest("epoch", bad))
        }
        try reject(QTextRequest("epoch", "-62135596800.0001", mode: .seconds))
        try reject(QTextRequest("epoch", "253402300800", mode: .seconds))
        print("epoch passed signed fractions, time zone offsets, daylight saving, range boundaries and invalid dates.")

        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try QTextRequest("count", "discarded").convert() }
            catch is CancellationError { return true }
            return false
        }
        guard try await cancelled.value else { throw QError("Cancelled conversions must stop.") }
        print("All 9 text tools passed.")
    }
}
