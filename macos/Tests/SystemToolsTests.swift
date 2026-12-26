import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Compile with Shared.swift and SystemTools.swift. All inputs are synthetic.
// No external traffic, user input, Accessibility requests or display changes.
@main
enum SystemToolsTests {
    @MainActor static func main() async throws {
        async let previewElapsed: Duration = timedPreview()
        let complete = try SystemNetworkReport(json: """
        {
            "dl_throughput": 125500000, "ul_throughput": 750000,
            "base_rtt": 9.3, "responsiveness": 812,
            "interface_name": "en0", "error_code": 0, "other_fields": []
        }
        """)
        precondition(complete.downloadMbps == 125.5 && complete.uploadMbps == 0.75)
        precondition(complete.latencyMS == 9.3 && complete.responsiveness == 812)
        precondition(complete.interface == "en0" && complete.summary.contains("RPM"))
        let partial = try SystemNetworkReport(json: #"{"ul_throughput":18000000,"base_rtt":-1}"#)
        precondition(partial.uploadMbps == 18 && partial.downloadMbps == nil && partial.latencyMS == nil)
        precondition(partial.summary.contains("Upload") && !partial.summary.contains("Download"))
        for bad in ["", "invalid", "{}", #"{"error_code":-2,"dl_throughput":8000}"#,
                    #"{"error_domain":"NetworkQualityErrorDomain","ul_throughput":55000000}"#,
                    #"{"dl_throughput":"invalid"}"#, #"{"dl_throughput":-1}"#] {
            precondition((try? SystemNetworkReport(json: bad)) == nil)
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("System tests \(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try await network(scratch)

        for buttons in 1...6 {
            for gap in [500, 1000, 2000] {
                let plan = try SystemClickPlan(buttons: buttons, cycles: 30 / buttons, intervalMS: gap)
                precondition(plan.order.count == buttons * (30 / buttons))
                precondition(plan.order.count <= 30 && plan.intervalMS == gap)
                precondition(plan.order.enumerated().allSatisfy { $0.element == $0.offset % buttons })
            }
        }
        for (buttons, cycles, gap) in [(0, 1, 1000), (-1, 1, 500), (7, 1, 500), (1, 0, 500),
                                       (6, 6, 500), (2, Int.max, 2000), (1, 1, 0), (1, 1, 499)] {
            precondition((try? SystemClickPlan(buttons: buttons, cycles: cycles, intervalMS: gap)) == nil)
        }
        try await clickSequence()

        let neutral = SystemTonePreview()
        for code in 0...255 {
            let input = Double(code) / 255
            precondition(abs(neutral.channel(input, temperature: 1) - input) < 1e-12)
        }
        for shadow in [-100.0, 100] {
            for highlight in [-100.0, 100] {
                for gamma in [0.6, 1.8] {
                    let curve = SystemTonePreview(shadows: shadow, highlights: highlight, gamma: gamma, warmth: 100)
                    for temperature in [-1.0, 0, 1] {
                        var last = 0.0
                        for code in 0...255 {
                            let output = curve.channel(Double(code) / 255, temperature: temperature)
                            precondition(output >= last && output <= 1)
                            last = output
                        }
                    }
                }
            }
        }
        try await displayAdjustment()
        try presets()
        try await photo()
        try await filePreview(scratch)
        await session()
        let elapsed = await previewElapsed
        precondition(elapsed >= .seconds(10) && elapsed < .seconds(25))
        print("display: oriented TIFF and named saved profile, checked output channels, untouched source, malformed image, real preview timer invoked the close handler after \(elapsed).")
        print("System tools passed. Network JSON, bounded click plans, colour curves, preset persistence, photo RGB and alpha, timed preview cleanup.")
    }

    static func network(_ scratch: URL) async throws {
        let file = scratch.appendingPathComponent("test results.json")
        let data = """
        {"dl_throughput":1025000000,"ul_throughput":34440000,"base_rtt":28.25,
         "responsiveness":1274,"interface_name":"lo0","cli_options":["-M","15","-c"],
         "extra":{"measurements":[100,101,103]}}
        """
        try Data(data.utf8).write(to: file)
        let report = try await SystemNetworkReport.measure { name, args in
            precondition(name == "/usr/bin/networkQuality" && args == ["-M", "15", "-c"])
            return try await Q.run("/bin/cat", [file.path])
        }
        precondition(report.downloadMbps == 1025 && report.uploadMbps == 34.44)
        precondition(report.latencyMS == 28.25 && report.responsiveness == 1274 && report.interface == "lo0")
        let summary = report.summary.components(separatedBy: "\n")
        precondition(summary.count == 4 && summary[0].hasSuffix(" Mbps") && summary[1].hasSuffix(" Mbps"))
        precondition(summary[2].hasSuffix(" ms") && summary[3].hasSuffix(" RPM"))
        let tiny = try SystemNetworkReport(json: #"{"ul_throughput":250}"#)
        precondition(tiny.summary.contains("<") && SystemNetworkReport.format(0) != SystemNetworkReport.format(0.00025))
        let unavailable = try? await SystemNetworkReport.measure { _, _ in
            try await Q.run("/bin/cat", [scratch.appendingPathComponent("missing").path])
        }
        precondition(unavailable == nil)

        let interrupted = Task {
            try await SystemNetworkReport.measure { _, _ in
                try await Q.run("/bin/sleep", ["10"])
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        let cancelledAt = ContinuousClock.now
        interrupted.cancel()
        do {
            _ = try await interrupted.value
            preconditionFailure("A cancelled speed test returned data.")
        } catch is CancellationError {}
        precondition(cancelledAt.duration(to: .now) < .seconds(6))
        let late = Task {
            try await SystemNetworkReport.measure { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return data
            }
        }
        do {
            _ = try await late.value
            preconditionFailure("A late process response escaped cancellation.")
        } catch is CancellationError {}
        print("netcheck: command arguments, process stdout, units, missing file, child cancellation and late response passed.")

        // Never start the live service. The real CLI gets only a deliberately
        // invalid local configuration under a deny-all networking sandbox.
        let sandbox = "/usr/bin/sandbox-exec"
        let policy = ["-p", "(version 1) (allow default) (deny network*)"]
        guard let help = try? await Q.run(sandbox, policy + ["/usr/bin/networkQuality", "-h"]),
              help.contains("-C"), help.contains("-c"), help.contains("-M") else {
            print("netcheck: sandboxed networkQuality fixture unavailable on this host.")
            return
        }
        let config = scratch.appendingPathComponent("invalid.json")
        try Data("{}".utf8).write(to: config)
        do {
            _ = try await SystemNetworkReport.measure { name, args in
                try await Q.run(sandbox, policy + [name, "-I", "lo0", "-C", config.absoluteString] + args)
            }
            preconditionFailure("networkQuality accepted an empty configuration.")
        } catch let error as QError {
            precondition(error.message.contains("speed test failed") || error.message.contains("networkQuality"))
            print("netcheck: isolated macOS CLI rejected an empty file configuration. \(error.message.prefix(110))")
        }
    }

    @MainActor static func clickSequence() async throws {
        typealias Target = SystemClickTarget<NSObject>
        let window = NSObject()
        let controls = [NSObject(), NSObject(), NSObject()]
        let names = ["Add two", "Triple", "Subtract one"]
        let targets = controls.indices.map { index in
            Target(point: CGPoint(x: -200 + 50 * index, y: 120), windowNumber: 10, pid: 313,
                   appName: "Fixture", label: names[index], window: window, button: controls[index])
        }
        let start = ContinuousClock.now
        var clock = start
        var largestSlice = Duration.zero
        let pause: (Int) async throws -> Void = { ms in
            try await SystemClickPlan.wait(milliseconds: ms, now: { clock }, sleep: { next in
                largestSlice = max(largestSlice, clock.duration(to: next))
                clock = next
            }, validate: {})
        }
        var countdown = [Int]()
        try await SystemClickPlan.countdown(pause: pause) { countdown.append($0) }
        precondition(countdown == [5, 4, 3, 2, 1] && start.duration(to: clock) == .seconds(5))
        let plan = try SystemClickPlan(buttons: 3, cycles: 2, intervalMS: 500)
        var progress = [Int](), presses = [String](), times = [Duration]()
        var total = 0
        try await plan.execute(targets, pause: pause, read: { point in
            guard let target = targets.first(where: { $0.point == point }) else { throw QError("Unknown point") }
            return target
        }, validate: {}, now: { clock }, update: { progress.append($0) }) { current in
            presses.append(current.label)
            times.append(start.duration(to: clock))
            if current.button === controls[0] { total += 2 }
            else if current.button === controls[1] { total *= 3 }
            else if current.button === controls[2] { total -= 1 }
        }
        precondition(presses == names + names && progress == Array(1...6) && total == 20)
        precondition(times == (0..<6).map { Duration.milliseconds(5000 + $0 * 500) })
        precondition(largestSlice <= .milliseconds(80))

        // Same label at the same point does not authorize a replacement
        // control, another window or a different app.
        let first = targets[0]
        for change in 0...6 {
            let fresh = Target(point: change == 0 ? .zero : first.point, windowNumber: change == 1 ? 11 : 10,
                               pid: change == 2 ? 314 : 313, appName: "Fixture",
                               label: change == 3 ? "Replaced" : first.label,
                               window: change == 4 ? NSObject() : first.window,
                               button: change == 5 ? NSObject() : first.button)
            var count = 0
            do {
                try await plan.execute(targets, pause: pause, read: { _ in
                    if change == 6 { clock = clock.advanced(by: .seconds(2)) }
                    return fresh
                }, validate: {}, now: { clock }, update: { _ in }, press: { _ in count += 1 })
                preconditionFailure("Changed or delayed control was accepted.")
            } catch is QError {}
            precondition(count == 0)
        }
        var count = 0, stopped = false
        do {
            try await plan.execute(targets, pause: pause, read: { point in
                if point == targets[1].point { stopped = true; return targets[1] }
                return first
            }, validate: { if stopped { throw CancellationError() } }, update: { _ in }, press: { _ in count += 1 })
            preconditionFailure("Stop during inspection was ignored.")
        } catch is CancellationError {}
        precondition(count == 1)

        count = 0
        do {
            try await plan.execute(targets, pause: pause, read: { _ in first }, validate: {}, update: { _ in }) { _ in
                count += 1
                throw QError("Unconfirmed action")
            }
            preconditionFailure("A failing action should terminate the whole run.")
        } catch let error as QError { precondition(error.message == "Unconfirmed action") }
        precondition(count == 1)
        do {
            try await SystemClickPlan.wait(milliseconds: 500, now: { clock },
                                           sleep: { clock = $0.advanced(by: .seconds(2)) }, validate: {})
            preconditionFailure("A suspended timer resumed the click sequence.")
        } catch is QError {}

        let realStart = ContinuousClock.now
        let real = try SystemClickPlan(buttons: 1, cycles: 2, intervalMS: 500)
        var realTimes: [Duration] = []
        try await real.execute([first], pause: { try await SystemClickPlan.wait(milliseconds: $0, validate: {}) },
                               read: { _ in first }, validate: {}, update: { _ in }) { _ in
            realTimes.append(realStart.duration(to: .now))
        }
        precondition(realTimes.count == 2 && realTimes[1] - realTimes[0] >= .milliseconds(500))
        var afterCancel = 0
        let cancelled = Task {
            try await real.execute([first], pause: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }, read: { _ in first }, validate: {}, update: { _ in }, press: { _ in afterCancel += 1 })
        }
        do {
            try await cancelled.value
            preconditionFailure("A cancelled pause led to a later press.")
        } catch is CancellationError {}
        precondition(afterCancel == 1)
        print("clicker: fake target total \(total), ordered 6-step plan, \(largestSlice) stop polling, actual gap \(realTimes[1] - realTimes[0]), 7 target changes, stop and no retry passed.")
    }

    @MainActor private final class FakeDisplay: SystemDisplayDevice {
        let original = SystemDisplayTable(red: [0, 0.3, 0.94], green: [0.01, 0.4, 0.99], blue: [0.02, 0.5, 1])
        lazy var table = original
        var target = SystemDisplayTarget(id: 7, uuid: "external", profile: Data([3]))
        var offline = false
        var ignore = false
        var deny = false
        var failAfterWrite = false
        var writes: [SystemDisplayTable] = []

        func identify(_ id: CGDirectDisplayID) throws -> SystemDisplayTarget {
            guard id == target.id, !offline else { throw QError("Unavailable.") }
            return target
        }

        func read(_ id: CGDirectDisplayID) throws -> SystemDisplayTable {
            precondition(id == 7)
            return table
        }

        func write(_ value: SystemDisplayTable, to display: SystemDisplayTarget) throws {
            precondition(display == target && display.id == 7 && !offline)
            writes.append(value)
            if deny { throw QError("Denied.") }
            if !ignore { table = value }
            if failAfterWrite {
                failAfterWrite = false
                throw QError("Interrupted.")
            }
        }
    }

    @MainActor static func displayAdjustment() async throws {
        let device = FakeDisplay()
        let original = device.original
        let warm = SystemTonePreview(warmth: 100)
        let adjusted = try original.adjusted(warm)
        // The calibrated middle blue sample is evaluated at x = 0.4.
        precondition(adjusted.red == original.red && adjusted.green == original.green)
        precondition(abs(adjusted.blue[1] - 0.404) < 0.00001 && abs(adjusted.blue[2] - 0.8) < 0.00001)
        precondition((try? original.adjusted(.init())) == original)
        precondition((try? original.adjusted(.init(gamma: .nan))) == nil)
        for tone in [SystemTonePreview(shadows: 80), .init(highlights: -30), .init(gamma: 1.4)] {
            let table = try original.adjusted(tone)
            let x = Float(tone.channel(0.5, temperature: 0))
            let expected: Float = x <= 0.5 ? x * 0.6 : 0.3 + (x - 0.5) * 1.28
            precondition(abs(table.red[1] - expected) < 0.00001 && table.red != original.red)
        }

        let session = SystemDisplayAdjustment(device: device)
        session.select(9)
        session.apply(warm, to: 9)
        precondition(!session.canApply && !session.unavailable.isEmpty && device.writes.isEmpty)
        for red: [Float] in [[], [0], [0, .nan, 1], [0, 0.5, 2], [0, 0, 0]] {
            device.table = .init(red: red, green: original.green, blue: original.blue)
            session.select(7)
            session.apply(warm, to: 7)
            precondition(!session.canApply && device.writes.isEmpty)
        }
        device.table = original
        session.select(7)
        session.apply(.init(), to: 7)
        session.apply(.init(gamma: .infinity), to: 7)
        session.apply(warm, to: 9)
        precondition(session.canApply && device.writes.isEmpty)

        var deadlines: [ContinuousClock.Instant] = []
        session.apply(warm, to: 7) { deadlines.append($0) }
        precondition(session.phase == .testing(15) && device.table == adjusted)
        for _ in 0..<100 where session.active { await Task.yield() }
        precondition(deadlines.count == 15 && deadlines[0].duration(to: deadlines[14]) == .seconds(14))
        precondition(session.phase == .preview && device.writes == [adjusted, original])
        session.apply(warm, to: 7) { _ in throw QError("Timer failed.") }
        for _ in 0..<100 where session.active { await Task.yield() }
        precondition(!session.active && device.table == original)

        // Keep cancels the timer. Repeated Apply, Restore and quit hooks must
        // never stack transforms or replace the backup with the changed table.
        device.writes = []
        session.apply(warm, to: 7) { _ in }
        session.keep()
        session.apply(.init(gamma: 1.3), to: 7)
        await Task.yield()
        precondition(session.phase == .kept && device.writes == [adjusted])
        session.restore()
        session.restore()
        precondition(device.writes == [adjusted, original] && session.canApply)

        device.ignore = true
        session.apply(warm, to: 7)
        precondition(!session.active && !session.message.isEmpty && device.table == original)
        device.ignore = false
        device.deny = true
        session.apply(warm, to: 7)
        precondition(!session.active && session.message == "Denied." && device.table == original)
        device.deny = false
        device.failAfterWrite = true
        session.apply(warm, to: 7)
        precondition(!session.active && session.message == "Interrupted." && device.table == original)

        session.apply(warm, to: 7)
        device.deny = true
        session.restore()
        precondition(session.phase == .restoreNeeded && !session.canApply && device.table == adjusted)
        device.deny = false
        device.offline = true
        session.select(9)
        precondition(session.phase == .restoreNeeded)
        device.offline = false
        session.select(7)
        precondition(session.canApply && device.table == original)

        // Even a one-step change can fall inside driver quantization
        // tolerance. An ignored restore must never be reported as a success.
        session.apply(.init(warmth: 1), to: 7)
        device.ignore = true
        session.restore()
        precondition(session.phase == .restoreNeeded && device.table != original)
        device.ignore = false
        session.restore()
        precondition(session.canApply && device.table == original)

        let external = try original.adjusted(.init(gamma: 1.4))
        session.apply(warm, to: 7)
        device.table = external
        session.restore()
        precondition(!session.active && device.table == external)
        session.apply(warm, to: 7)
        session.select(9)
        precondition(!session.active && device.table == external && !session.canApply)

        // The OS may reuse a display ID or switch profiles under a live tool.
        session.select(7)
        let target = device.target
        device.target = .init(id: 7, uuid: "other", profile: target.profile)
        session.apply(warm, to: 7)
        precondition(!session.active && device.table == external)
        device.target = target
        session.select(7)
        session.apply(warm, to: 7)
        device.target = .init(id: 7, uuid: target.uuid, profile: Data([4]))
        let writeCount = device.writes.count
        session.restore()
        precondition(device.writes.count == writeCount && !session.active)
        print("display: simulated calibration, selected target, timeout, Keep, restore/retry, hot-plug, profile changes and rejected writes passed.")
    }

    static func presets() throws {
        var library = SystemToneLibrary()
        let warm = SystemTonePreview(warmth: 40)
        try library.save(warm, named: "  Warm  ")
        try library.save(.init(gamma: 1.15), named: "Shadows")
        try library.save(.init(warmth: 60), named: "WARM")
        precondition(library.items.count == 2 && library.find(" warm ")?.tone.warmth == 60)
        let restored = try SystemToneLibrary(data: library.encoded())
        precondition(library.items == restored.items)
        library.remove(restored.items[0])
        precondition(library.find("warm") == nil && library.find("shadows")?.tone.gamma == 1.15)
        for invalid in ["", "  ", "A\nB", String(repeating: "a", count: 61)] {
            precondition((try? library.save(warm, named: invalid)) == nil)
        }
        precondition((try? library.save(.init(gamma: 0), named: "Bad")) == nil)
        precondition((try? library.save(.init(warmth: .nan), named: "Bad")) == nil)
        precondition((try? SystemToneLibrary(data: Data("broken".utf8))) == nil)
        let outOfRange = try JSONEncoder().encode([SystemToneLibrary.Preset(name: "Invalid", tone: .init(shadows: 500))])
        precondition((try? SystemToneLibrary(data: outOfRange)) == nil)
    }

    static func fixture(width: Int) throws -> CGImageSource {
        let pair: [UInt8] = [140, 80, 52, 255, 22, 100, 240, 128]
        let bytes = Data(Array(repeating: pair, count: width).joined())
        let png = NSMutableData()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big)
        guard let provider = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: info,
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let encoder = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Could not create synthetic test image.") }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder), let source = CGImageSourceCreateWithData(png, nil)
        else { throw QError("Could not read synthetic PNG.") }
        return source
    }

    static func photo() async throws {
        // Independent, hand-calculated reference values for all four sliders.
        let shadow = SystemTonePreview(shadows: 100).channel(0.25, temperature: 0)
        let highlight = SystemTonePreview(highlights: -100).channel(0.75, temperature: 0)
        let gamma = SystemTonePreview(gamma: 1.5).channel(0.125, temperature: 0)
        let coolRed = SystemTonePreview(warmth: -100).channel(0.5, temperature: -1)
        precondition(abs(shadow - 0.344921875) < 1e-12 && abs(highlight - 0.655078125) < 1e-12)
        precondition(abs(gamma - 0.25) < 1e-12 && abs(coolRed - 0.4) < 1e-12)
        let bounded = try SystemPreviewPhoto(source: fixture(width: 1800))
        precondition(bounded.original.width <= 1440)
        let photo = try SystemPreviewPhoto(source: fixture(width: 2))
        try await sliderDrag(photo)
        let neutral = try await photo.adjusted(.init())
        guard let before = neutral.dataProvider?.data as Data? else { throw QError("Missing pixels.") }
        let tone = SystemTonePreview(shadows: 70, highlights: -24, gamma: 1.2, warmth: 45)
        let altered = try await photo.adjusted(tone)
        guard let after = altered.dataProvider?.data as Data? else { throw QError("Missing adjusted pixels.") }
        precondition(before.count == 16 && after.count == before.count && after != before)
        precondition(photo.original.dataProvider?.data as Data? == before)
        for i in before.indices {
            if i % 4 == 3 {
                precondition(before[i] == after[i])
            } else {
                let expected = tone.channel(Double(before[i]) / 255, temperature: Double(i % 4) - 1)
                precondition(after[i] == UInt8((expected * 255).rounded()))
            }
        }
    }

    static func filePreview(_ folder: URL) async throws {
        // EXIF orientation 6 turns ABC / DEF into DA / EB / FC.
        let colours: [[UInt8]] = [[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255],
                                  [64, 128, 192, 255], [6, 12, 16, 255], [252, 246, 240, 255]]
        let source = Data(colours.joined())
        let file = folder.appendingPathComponent("Épreuve · 50%.tiff")
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big)
        guard let provider = CGDataProvider(data: source as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 12,
                                  space: space, bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent),
              let output = CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString, 1, nil)
        else { throw QError("Could not prepare TIFF fixture.") }
        CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw QError("Could not encode TIFF fixture.") }
        let originalFile = try Data(contentsOf: file)
        let photo = try await SystemPreviewPhoto.load(file)
        guard photo.original.width == 2, photo.original.height == 3 else {
            throw QError("Expected 2 × 3 oriented TIFF. Got \(photo.original.width) × \(photo.original.height).")
        }
        let oriented = Data([3, 0, 4, 1, 5, 2].flatMap { colours[$0] })
        guard photo.original.dataProvider?.data as Data? == oriented else {
            throw QError("The reference photo lost its orientation or original channels.")
        }
        let preset = folder.appendingPathComponent("Presets.json")
        var library = SystemToneLibrary()
        try library.save(.init(warmth: 100), named: "Abendlicht · Bildschirm 2")
        try library.encoded().write(to: preset)
        let restored = try SystemToneLibrary(data: Data(contentsOf: preset))
        guard let saved = restored.find("Abendlicht · Bildschirm 2") else { throw QError("Missing preset.") }
        let adjusted = try await photo.adjusted(saved.tone)
        var expected = oriented
        for i in stride(from: 2, to: expected.count, by: 4) {
            expected[i] = UInt8((Double(expected[i]) * 0.8).rounded())
        }
        precondition(expected != oriented && adjusted.dataProvider?.data as Data? == expected)
        let reset = try await photo.adjusted(.init())
        let finalFile = try Data(contentsOf: file)
        precondition(reset.dataProvider?.data as Data? == oriented && finalFile == originalFile)

        let bad = folder.appendingPathComponent("invalid.png")
        try Data("invalid fixture".utf8).write(to: bad)
        let invalid = try? await SystemPreviewPhoto.load(bad)
        let invalidTone = try? await photo.adjusted(.init(gamma: .infinity))
        precondition(invalid == nil && invalidTone == nil)
    }

    @MainActor static func sliderDrag(_ photo: SystemPreviewPhoto) async throws {
        let renderer = SystemToneRenderer()
        var frames: [Data] = []
        renderer.request(.init())
        try await renderer.render(photo) { image in
            frames.append(image.dataProvider!.data! as Data)
            // New input arrives while publishing. Render only the latest
            // pending position and keep the original frame visible meanwhile.
            if frames.count == 1 {
                for step in 1...120 {
                    renderer.request(.init(gamma: 0.6 + Double(step) / 100, warmth: 50))
                }
            }
        }
        let final = try await photo.adjusted(.init(gamma: 1.8, warmth: 50))
        precondition(frames == [photo.original.dataProvider!.data! as Data, final.dataProvider!.data! as Data])
        precondition(frames[0] != frames[1])

        // Removing the photo cancels an outstanding update. Its old work
        // must never replace a newly selected image.
        var oldFrames = 0
        let cancelled = Task {
            renderer.request(.init(warmth: -80))
            try await renderer.render(photo) { _ in
                oldFrames += 1
                precondition(oldFrames == 1, "Stale preview after cancellation.")
                renderer.request(.init(warmth: 90))
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await cancelled.value
            preconditionFailure("Cancelled render succeeded.")
        } catch is CancellationError {}
        let replacement = try SystemPreviewPhoto(source: fixture(width: 5))
        renderer.request(.init())
        var next: CGImage?
        try await renderer.render(replacement) { next = $0 }
        precondition(oldFrames == 1 && next === replacement.original)
        print("display: slider updates coalesced, final pixels match and stale photo work cancelled.")
    }

    @MainActor static func timedPreview() async -> Duration {
        let preview = SystemPreviewSession()
        let start = ContinuousClock.now
        let elapsed = await withCheckedContinuation { finished in
            preview.start { finished.resume(returning: start.duration(to: .now)) }
        }
        precondition(preview.remaining == 0)
        return elapsed
    }

    @MainActor static func session() async {
        let preview = SystemPreviewSession()
        var deadlines: [ContinuousClock.Instant] = []
        var closed = 0
        await withCheckedContinuation { finished in
            preview.start(wait: { deadlines.append($0) }, dismiss: { closed += 1; finished.resume() })
            precondition(preview.remaining == 10)
        }
        precondition(deadlines.count == 10 && deadlines[0].duration(to: deadlines[9]) == .seconds(9))
        precondition(preview.remaining == 0 && closed == 1)
        preview.start(wait: { _ in }, dismiss: { closed += 1 })
        preview.stop()
        preview.stop()
        precondition(preview.remaining == 0 && closed == 2)
        preview.start(wait: { _ in }, dismiss: { closed += 1 })
        preview.windowWillClose(Notification(name: .init("MockWindowClosed")))
        precondition(preview.remaining == 0 && closed == 2)
        preview.start(wait: { _ in }, dismiss: { closed += 1 })
        await withCheckedContinuation { finished in
            preview.start(wait: { _ in throw QError("Clock unavailable") }, dismiss: { closed += 1; finished.resume() })
        }
        precondition(preview.remaining == 0 && closed == 4)
    }
}
