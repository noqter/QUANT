import CoreImage
import Foundation

// Compile with Shared.swift and Utilities.swift. All inputs are local, generated
// fixtures. No windows, clock changes, network or clipboard access are needed.
@main
enum UtilityTests {
    private static func check(_ result: Bool, line: Int = #line) throws {
        if !result { throw QError("Utility check failed on line \(line).") }
    }

    private static func sizes() throws {
        try check(UtilityNumbers.sizes("1024", from: 2)?.map(\.line) ==
                  ["1024000000 B", "1024000 KB", "1024 MB", "1.024 GB", "0.001024 TB"])
        try check(UtilityNumbers.sizes(" 1,25 ", from: 4)?.first?.line == "1250000000000 B")
        try check(UtilityNumbers.sizes("1", from: 0)?.last?.line == "0.000000000001 TB")
        try check(UtilityNumbers.sizes("0", from: 3)?.allSatisfy { $0.value == "0" } == true)
        let equivalent = ["1234567890123.75", "1234567890.12375", "1234567.89012375",
                          "1234.56789012375", "1.23456789012375"]
        for i in equivalent.indices {
            let rows = UtilityNumbers.sizes(equivalent[i], from: i)
            try check(rows?.map(\.value) == equivalent)
            try check(rows?.map(\.unit) == ["B", "KB", "MB", "GB", "TB"])
        }
        let large = String(repeating: "9", count: 38)
        try check(UtilityNumbers.sizes(large, from: 4)?.first?.value == large + String(repeating: "0", count: 12))
        for pasted in ["1,234,567,890,123.75", "1.234.567.890.123,75", "1 234 567 890 123,75",
                       "1\u{202f}234\u{202f}567\u{202f}890\u{202f}123.75"] {
            try check(UtilityNumbers.sizes(pasted, from: 0)?.map(\.value) == equivalent)
        }
        try check(UtilityNumbers.sizes("1,002.3", from: 0)?.first?.value == "1002.3")
        try check(UtilityNumbers.sizes("1 000", from: 0)?.first?.value == "1000")
        try check(UtilityNumbers.sizes("1,002", from: 0)?.first?.value == "1.002")
        try check(UtilityNumbers.sizes("1.002", from: 0)?.first?.value == "1.002")
        try check(UtilityNumbers.sizes("1", from: -1) == nil)
        try check(UtilityNumbers.sizes("1", from: 5) == nil)
        for invalid in ["", "-1", "1.2.3", "12kg", "inf", "NaN", "1e128", "0x1p2", "1e-126",
                        large + "1", "1e+", "1,02.3", "1 00", "1.23.456", "0,125.3", "1,,234", "4%"] {
            try check(UtilityNumbers.sizes(invalid, from: 2) == nil)
        }
        print("Data size: 25 decimal conversions, grouped numbers, 38 significant digits and invalid entries.")
    }

    private static func percentages() throws {
        try check(UtilityNumbers.percentages("300", rate: "1")?.map(\.line) ==
                  ["1 % → 3", "Discounted → 297", "Increased → 303"])
        try check(UtilityNumbers.percentages("0.29", rate: "10")?.map(\.value) == ["0.029", "0.261", "0.319"])
        try check(UtilityNumbers.percentages("2e2", rate: "-12,5")?.map(\.value) == ["-25", "225", "175"])
        try check(UtilityNumbers.percentages("5", rate: "0")?.map(\.value) == ["0", "5", "5"])
        try check(UtilityNumbers.percentages("125", rate: "4")?.map(\.value) == ["5", "120", "130"])
        try check(UtilityNumbers.percentages("0.01", rate: "10000")?.map(\.value) == ["1", "-0.99", "1.01"])
        try check(UtilityNumbers.percentages("0.01", rate: "-10000")?.map(\.value) == ["-1", "1.01", "-0.99"])
        try check(UtilityNumbers.percentages("-89.20", rate: "12.5")?.map(\.value) == ["-11.15", "-78.05", "-100.35"])
        for pasted in ["1.234,56", "1,234.56", "1\u{00a0}234,56", "1234.56"] {
            try check(UtilityNumbers.percentages(pasted, rate: "19 %")?.map(\.value) == ["234.5664", "999.9936", "1469.1264"])
        }
        try check(UtilityNumbers.percentages("200", rate: "−12,5%")?.map(\.value) == ["-25", "225", "175"])
        // Foundation can report success when rounding the product or the total.
        try check(UtilityNumbers.percentages(String(repeating: "3", count: 34), rate: "1200.01") == nil)
        try check(UtilityNumbers.percentages(String(repeating: "2", count: 35), rate: "99.99") == nil)
        try check(UtilityNumbers.percentages("1e-128", rate: "10") == nil)
        try check(UtilityNumbers.percentages("2", rate: "10001") == nil)
        try check(UtilityNumbers.percentages("2", rate: "-10000.01") == nil)
        try check(UtilityNumbers.percentages("2", rate: "1 %")?.first?.value == "0.02")
        for bad in ["12%%", "%10", "15 % off", "1,2.34%", String(repeating: "9,", count: 50_000)] {
            try check(UtilityNumbers.percentages("2", rate: bad) == nil)
        }
        print("Percentages: pasted invoices, signed rates with %, exact calculations and precision limits.")
    }

    @MainActor private static func stopwatch() async throws {
        let start = ContinuousClock.now
        let watch = UtilityClock(countsDown: false)
        watch.toggle(at: start)
        watch.lap(at: start)
        watch.lap(at: start + .milliseconds(1234))
        watch.lap(at: start + .milliseconds(1234))
        watch.toggle(at: start + .seconds(3))
        try check(watch.paused && watch.elapsed(at: start + .seconds(100)) == .seconds(3))
        watch.toggle(at: start + .seconds(120))
        watch.lap(at: start + .seconds(122))
        try check(watch.laps == [.milliseconds(1234), .seconds(5)])
        try check(watch.split(0) == .milliseconds(1234) && watch.split(1) == .milliseconds(3766))
        try check(UtilityClock.format(.milliseconds(3_661_999)) == "01:01:01.99")
        try check(UtilityClock.format(.seconds(360_000)) == "100:00:00.00")
        watch.reset()
        try check(!watch.running && watch.laps.isEmpty && watch.elapsed() == .zero)

        watch.toggle(at: start)
        var tick = 0
        var sum = Duration.zero
        for i in 0..<500 {
            tick += 94_551 + ((i * 397) % 8_762)
            watch.lap(at: start + .milliseconds(tick))
            sum += watch.displayedSplit(i)
            try check(sum == .milliseconds(10 * (tick / 10)))
            try check(UtilityClock.format(sum) == UtilityClock.format(watch.laps[i]))
        }
        watch.reset()

        let realStart = ContinuousClock.now
        watch.toggle(at: realStart)
        try await Task.sleep(for: .milliseconds(75))
        let beforePause = ContinuousClock.now
        watch.toggle()
        let afterPause = ContinuousClock.now
        let frozen = watch.elapsed()
        try check(frozen >= .milliseconds(75) && frozen >= beforePause - realStart && frozen <= afterPause - realStart)
        try await Task.sleep(for: .milliseconds(25))
        try check(watch.elapsed() == frozen)
        print("Stopwatch: 500 cumulative displayed splits, duplicates, pause, resume, reset, real interval \(frozen).")
    }

    @MainActor private static func countdown() async throws {
        let start = ContinuousClock.now
        let timer = UtilityClock(countsDown: true)
        try check(timer.limit == .seconds(300))
        try check(UtilityClock.format(.milliseconds(1), roundingUp: true) == "00:00:00.01")
        try check(UtilityClock.format(.milliseconds(999), roundingUp: true) == "00:00:01.00")
        try check(UtilityClock.format(.milliseconds(59_999), roundingUp: true) == "00:01:00.00")
        try check(UtilityClock.format(.zero, roundingUp: true) == "00:00:00.00")
        timer.minutes = " 0 "
        timer.toggle(at: start)
        try check(!timer.valid && !timer.running)
        for seconds in ["60", "-1", "1.5", "invalid", ""] {
            timer.seconds = seconds
            try check(!timer.valid)
        }
        timer.seconds = "1"
        timer.toggle(at: start)
        timer.toggle(at: start + .milliseconds(350))
        try check(timer.paused && timer.elapsed(at: start + .seconds(20)) == .milliseconds(350))
        timer.toggle(at: start + .seconds(20))
        timer.lap(at: start + .milliseconds(20_500))
        try check(timer.laps.isEmpty && timer.elapsed(at: start + .milliseconds(20_649)) == .milliseconds(999))
        timer.finishIfDue(at: start + .milliseconds(20_650))
        try check(timer.finished && !timer.running)
        timer.toggle(at: start + .seconds(21))
        try check(timer.running && timer.elapsed(at: start + .milliseconds(21_100)) == .milliseconds(100))
        timer.reset()
        timer.minutes = "1440"
        try check(!timer.valid)
        timer.seconds = "0"
        try check(timer.limit == .seconds(86_400))
        timer.minutes = String(Int.max)
        try check(!timer.valid)
        timer.minutes = "0"
        timer.seconds = "1"

        // No visible view or refresh callback. Reopening must reveal an
        // expired countdown and a single click must start a fresh interval.
        let realStart = ContinuousClock.now
        timer.toggle(at: realStart)
        try await Task.sleep(for: .milliseconds(1050))
        try check(timer.elapsed() == .seconds(1) && timer.finished && !timer.running && !timer.paused)
        let restart = ContinuousClock.now
        timer.toggle(at: restart)
        timer.finishIfDue(at: realStart + .seconds(1))
        try check(timer.running && timer.elapsed(at: restart) == .zero)
        timer.reset()
        print("Countdown: 1 s to 24 h, subsecond rounding, paused interval excluded, hidden restart after \(restart - realStart).")
    }

    private static func picker() async throws {
        var buffer = UtilityEditorBuffer()
        let padded = (0..<10_000).map { "  Ticket \($0 % 8_000) – 東京  " }.joined(separator: "\r\n")
        let imported = (padded as NSString) as String
        try check(buffer.replace(with: imported))
        try check(buffer.text.isContiguousUTF8 && buffer.text.utf8.elementsEqual(padded.utf8))
        try check(!buffer.replace(with: imported))
        let tickets = try await UtilityChoices(text: buffer.text, unique: true).options()
        try check(tickets.count == 8_000 && tickets.first == "Ticket 0 – 東京" && tickets.last == "Ticket 7999 – 東京")
        let winners = UtilityChoices.draw(100, from: tickets)
        try check(Set(winners).count == 100 && Set(winners).isSubset(of: Set(tickets)))
        try check(buffer.replace(with: "Café") && buffer.replace(with: "Cafe\u{301}"))
        try check(buffer.text.utf8.elementsEqual("Cafe\u{301}".utf8))
        try check(buffer.replace(with: "") && buffer.text.isEmpty)

        var input = UtilityChoices(text: "  A \r\nB\n\nB\n C \t\n")
        try check(try await input.options() == ["A", "B", "B", "C"])
        input.unique = true
        let distinct = try await input.options()
        try check(distinct == ["A", "B", "C"])
        try check(UtilityChoices.draw(1, from: []).isEmpty)
        try check(UtilityChoices.draw(1, from: ["solo"]) == ["solo"])
        try check(UtilityChoices.draw(8, from: distinct).sorted() == distinct)
        let mixed = UtilityChoices(text: "A\rB\r\nC\nD\u{2028}E\u{2029}F\u{85}G\nA\n  \t ")
        let entries = try await mixed.options()
        try check(entries == ["A", "B", "C", "D", "E", "F", "G", "A"])
        try check(UtilityChoices.draw(100, from: entries).sorted() == entries.sorted())
        let composed = UtilityChoices(text: "Café")
        let decomposed = UtilityChoices(text: "Cafe\u{301}")
        try check(composed != decomposed)
        let selected = UtilityChoices.draw(1, from: try await decomposed.options())
        try check(selected.first?.utf8.elementsEqual(decomposed.text.utf8) == true)
        let population = (0..<1000).map(String.init)
        let available = Set(population)
        for count in [-1, 0, 1, 17, 100, 400] {
            let sample = UtilityChoices.draw(count, from: population)
            try check(sample.count == max(0, min(count, 100)) && Set(sample).count == sample.count)
            try check(Set(sample).isSubset(of: available))
        }
        print("Random picker: 10,000 pasted rows, deduplication, Unicode byte fidelity, 100 distinct choices.")
    }

    private static func symbols() async throws {
        let all = await UtilitySymbol.search("")
        try check(UtilitySymbol.groups.count == 12 && all.count > 800)
        try check(all.count == Set(all.map(\.glyph)).count)
        try check(UtilitySymbol.groups.reduce(0) { $0 + $1.symbols.unicodeScalars.count } == 930)
        for group in UtilitySymbol.groups {
            let matches = await UtilitySymbol.search("", group: group.name)
            try check(!matches.isEmpty && matches.allSatisfy { $0.group == group.name && group.symbols.contains($0.glyph) })
        }
        for symbol in all {
            let byCode = await UtilitySymbol.search(symbol.code.lowercased())
            try check(byCode.count == 1 && byCode.first?.glyph.utf8.elementsEqual(symbol.glyph.utf8) == true)
        }
        try check(await UtilitySymbol.search("€").map(\.glyph) == ["€"])
        try check(await UtilitySymbol.search("U+2192").map(\.glyph) == ["→"])
        try check(await UtilitySymbol.search("♥\u{FE0F}").map(\.glyph) == ["♥"])
        try check(await UtilitySymbol.search(" ☀\u{FE0E} ", group: "Nature").map(\.glyph) == ["☀"])
        try check(await UtilitySymbol.search("\u{FE0F}").isEmpty)
        try check(await UtilitySymbol.search("U+FFFF").isEmpty)
        try check(await UtilitySymbol.search("rightwards", group: "Arrows").contains { $0.glyph == "→" })
        try check(await UtilitySymbol.search("matem").contains { $0.glyph == "+" })
        try check(await UtilitySymbol.search("€", group: "Greek").isEmpty)
        for (query, expected) in [("right arrow", "→"), ("arrow right", "→"), ("left arrow", "←"),
                                  ("up arrow", "↑"), ("down arrow", "↓"), ("command", "⌘"),
                                  ("cmd", "⌘"), ("escape", "⎋"), ("backspace", "⌫"), ("π", "π"),
                                  ("greater than or equal", "≥"), ("plus minus", "±")] {
            try check(await UtilitySymbol.search(query).first?.glyph == expected)
        }
        try check(await UtilitySymbol.search("pi").prefix(3).contains { $0.glyph == "π" })
        try check(await UtilitySymbol.search("command", group: "Math").isEmpty)
        print("Symbol library: \(all.count) code points, 12 categories, aliases, word order and presentation variants.")
    }

    private static func qr() async throws {
        let files = FileManager.default
        // Foundation can ignore TMPDIR on macOS. Honor the fixture runner's
        // private scratch path before falling back to the platform default.
        let temporary = ProcessInfo.processInfo.environment["TMPDIR"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
        } ?? files.temporaryDirectory
        let scratch = temporary.appendingPathComponent("quant-qr-\(UUID())", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        let folder = scratch.appendingPathComponent("QR exports", isDirectory: true)
        // The registration domain exists only in this test process. Guard the
        // target before touching disk in case another setting overrides it.
        UserDefaults.standard.register(defaults: ["outputDirectory": folder.path])
        try check(Q.outputDirectory.standardizedFileURL == folder.standardizedFileURL)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: context,
                                        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else {
            throw QError("QR reader could not start.")
        }

        // An existing file at the chosen output folder must survive an export error.
        let obstruction = URL(fileURLWithPath: folder.path, isDirectory: false)
        let sentinel = Data("preserve this file".utf8)
        try sentinel.write(to: obstruction, options: .withoutOverwriting)
        let blocked = try await UtilityQR.render("output directory unavailable")
        var failed = false
        do { _ = try await blocked.save() } catch { failed = true }
        try check(failed && (try Data(contentsOf: obstruction)) == sentinel)
        try files.removeItem(at: obstruction)

        // The editor's SwiftUI state and QR render task share this equality
        // check. Canonically equivalent strings can encode different bytes.
        var input = UtilityEditorBuffer()
        try check(input.replace(with: "Café"))
        let composed = input
        try check(input.replace(with: "Cafe\u{301}"))
        try check(composed.text == input.text && composed != input)

        let payloads = [composed.text, input.text,
                        "https://example.test/a?x=3&y=4", "Příliš žluťoučký kůň", "東京 · 🌎\ne\u{301}",
                        "  leading and trailing spaces  \r\n", String(repeating: "a", count: 2331),
                        String(repeating: "9", count: 5596)]
        var exports = Set<URL>()
        for content in payloads {
            let code = try await UtilityQR.render(content)
            let url = try await code.save()
            try check(url.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
            try check(url.pathExtension == "png" && exports.insert(url).inserted)
            let data = try Data(contentsOf: url)
            try check(data == code.png && data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
            try check(code.image.width == code.image.height && code.image.width <= 1024)
            guard let image = CIImage(data: data),
                  let result = detector.features(in: image).first as? CIQRCodeFeature,
                  let descriptor = result.symbolDescriptor else {
                throw QError("Could not read the generated PNG.")
            }
            // Version 1 starts at 21 modules. Each version adds 4, plus
            // the four-module quiet zone at both edges of the exported PNG.
            let modules = 17 + 4 * descriptor.symbolVersion + 8
            try check(descriptor.errorCorrectionLevel == .levelM && code.image.width % modules == 0)
            try check(image.extent.width == CGFloat(code.image.width) && image.extent.height == image.extent.width)
            try check(result.messageString?.utf8.elementsEqual(content.utf8) == true)
            try check(code.modules == modules)
            for scale: CGFloat in [1, 2] {
                let points = code.enlargedSide(displayScale: scale)
                let pixels = Int(points * scale)
                try check(points <= 555 && pixels <= code.image.width && pixels % modules == 0 && pixels / modules >= 3)
            }
            // Exercise the non-Retina preview size, including a dense version 40 QR.
            let side = Int(code.enlargedSide(displayScale: 1))
            guard let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw QError("Could not allocate a preview.")
            }
            canvas.interpolationQuality = .none
            canvas.draw(code.image, in: CGRect(x: 0, y: 0, width: side, height: side))
            guard let preview = canvas.makeImage(),
                  let decoded = detector.features(in: CIImage(cgImage: preview)).first as? CIQRCodeFeature else {
                throw QError("The enlarged QR preview was unreadable.")
            }
            try check(decoded.messageString?.utf8.elementsEqual(content.utf8) == true)
        }
        try check(try files.contentsOfDirectory(atPath: folder.path).count == payloads.count)
        for invalid in ["", "\t  \n", String(repeating: "a", count: 2332), String(repeating: "0", count: 5597)] {
            do {
                _ = try await UtilityQR.render(invalid)
            } catch is QError { continue }
            throw QError("Accepted invalid QR content.")
        }
        print("QR: decoded \(exports.count) PNGs and enlarged previews, up to 2331 bytes and 5596 digits. Export failures preserved existing files.")
    }

    @MainActor static func main() async throws {
        try sizes()
        try percentages()
        try await stopwatch()
        try await countdown()
        try await picker()
        try await symbols()
        try await qr()
        print("All seven utility tools passed.")
    }
}
