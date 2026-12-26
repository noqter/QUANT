// Build with Shared.swift and Screen.swift. Pass an existing scratch directory.
// Capture commands are intercepted. No real display, pasteboard or downloads.
import AppKit
import CoreText
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import Translation
import UniformTypeIdentifiers

@main enum QScreenTests {
    static func check(_ condition: Bool, _ why: String) throws {
        if !condition { throw QError("Screen test failed — \(why)") }
    }

    static func main() async {
        do {
            try await run()
        } catch {
            print(error.localizedDescription)
            exit(EXIT_FAILURE)
        }
    }

    @MainActor static func run() async throws {
        guard CommandLine.arguments.count == 2 else { throw QError("Pass a scratch directory.") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("Screen #1 Ž \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await screenshots(root)
        try await recognition(root)
        try await liveFrames()
        try await translation(root)
    }

    static func canvas(_ width: Int, _ height: Int) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    }

    static func colours(width: Int, height: Int) -> CGImage {
        let c = canvas(width, height)
        let half = width / 2
        c.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: half, height: height))
        c.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        c.fill(CGRect(x: half, y: 0, width: half, height: height))
        c.clear(CGRect(x: half - 20, y: 0, width: 40, height: height))
        return c.makeImage()!
    }

    static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let c = canvas(1, 1)
        let sample = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
        c.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(UnsafeBufferPointer(start: c.data!.assumingMemoryBound(to: UInt8.self), count: 4))
    }

    static func textImage(_ rows: [String], dark: Bool = false) -> CGImage {
        let width = 1536, height = max(1, rows.count) * 172
        let c = canvas(width, height)
        c.setFillColor(gray: dark ? 0 : 1, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 68, nil)
        for (index, string) in rows.enumerated() {
            let line = NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 1 : 0, alpha: 1)
            ])
            c.textPosition = CGPoint(x: 44, y: height - 108 - index * 172)
            CTLineDraw(CTLineCreateWithAttributedString(line), c)
        }
        return c.makeImage()!
    }

    @MainActor static func screenshots(_ root: URL) async throws {
        let fm = FileManager.default
        let bytes = try await QScreenImage.png(colours(width: 7680, height: 240))
        let original = try await QScreenImage.png(colours(width: 512, height: 192))
        let red: [UInt8] = [255, 0, 0, 255], blue: [UInt8] = [0, 0, 255, 255]
        let start = ContinuousClock.now
        var temporary: URL?
        var ran = false
        let captured = try await QScreenImage.take(interactive: true, window: nil) { tool, args in
            ran = tool == "/usr/sbin/screencapture" && args.dropLast().elementsEqual(["-x", "-t", "png", "-i"])
            let file = URL(fileURLWithPath: args.last!)
            temporary = file.deletingLastPathComponent()
            let attributes = try fm.attributesOfItem(atPath: temporary!.path)
            try check((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700, "private capture directory")
            try bytes.write(to: file)
            return ""
        }
        try check(ran && ContinuousClock.now - start >= .milliseconds(165), "interactive capture flags and hiding delay")
        try check(!fm.fileExists(atPath: temporary!.path), "capture cleanup")
        try check(captured.png == bytes && captured.preview.width == 6144, "preview cap preserves the entire PNG")
        try check(pixel(captured.preview, 32, 32) == red && pixel(captured.preview, 6000, 32) == blue, "preview colours")
        try check(pixel(captured.preview, 3072, 32) == [0, 0, 0, 0], "preview transparency")
        let path: (String, String) throws -> URL = { name, ext in root.appendingPathComponent(name).appendingPathExtension(ext) }
        let saved = try await QScreenImage.save(captured.png, name: "Screen Ž", ext: "png", destination: path)
        let source = CGImageSourceCreateWithURL(saved as CFURL, nil)!
        let full = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        try check(full.width == 7680 && full.height == 240 && pixel(full, 7570, 160) == blue, "full-size export")
        do {
            _ = try await QScreenImage.save(original, name: "Screen Ž", ext: "png", destination: path)
            throw QError("An existing screenshot was overwritten.")
        } catch CocoaError.fileWriteFileExists {}
        try check(try Data(contentsOf: saved) == bytes, "previous output unchanged")

        var mainDisplay = false
        let shot = try await QScreenImage.capture(interactive: false) { _, args in
            mainDisplay = args.dropLast().elementsEqual(["-x", "-t", "png", "-m"])
            try original.write(to: URL(fileURLWithPath: args.last!))
            return ""
        }
        try check(mainDisplay && shot.png == original && shot.preview.width == 512, "main display flags and pixels")
        let tiff = NSMutableData()
        let writer = CGImageDestinationCreateWithData(tiff, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, shot.preview, [kCGImagePropertyOrientation: 6] as CFDictionary)
        try check(CGImageDestinationFinalize(writer), "rotated TIFF fixture")
        let rotated = try await QScreenImage.load(tiff as Data)
        try check(rotated.width == 192 && rotated.height == 512, "TIFF camera orientation")
        try check(pixel(rotated, 40, 40) == red && pixel(rotated, 40, 464) == blue, "actual orientation of rotated pixels")
        try check(QScreenImage.hex(NSColor(srgbRed: 1, green: 0.5, blue: 0.25, alpha: 1)) == "#FF8040", "sRGB hex rounding")

        // ImageIO alone can produce a plausible thumbnail from half a PNG.
        let truncated = bytes.prefix(bytes.count / 2)
        let broken = root.appendingPathComponent("incomplete.png")
        try truncated.write(to: broken)
        let partial = try? await QScreenImage.load(broken)
        let invalid = try? await QScreenImage.load(Data([0, 1, 2]))
        try check(partial == nil && invalid == nil, "invalid and incomplete input images")
        for content: Data? in [nil, Data(), truncated, tiff as Data] {
            var rejected = false
            do {
                _ = try await QScreenImage.capture(interactive: true) { _, args in
                    let file = URL(fileURLWithPath: args.last!)
                    temporary = file.deletingLastPathComponent()
                    try content?.write(to: file)
                    return ""
                }
            } catch is QError { rejected = true }
            try check(rejected && !fm.fileExists(atPath: temporary!.path), "missing, empty, incomplete or non-PNG capture")
        }

        let cancelled = Task {
            try await QScreenImage.capture(interactive: false) { _, args in
                let file = URL(fileURLWithPath: args.last!)
                temporary = file.deletingLastPathComponent()
                try original.write(to: file)
                withUnsafeCurrentTask { $0?.cancel() }
                return ""
            }
        }
        do {
            _ = try await cancelled.value
            throw QError("Cancelled capture returned an image.")
        } catch is CancellationError {}
        try check(!fm.fileExists(atPath: temporary!.path), "capture cancellation removes the temporary PNG")
        var started = false
        let beforeSelection = Task { @MainActor in
            try await QScreenImage.take(interactive: true, window: nil) { _, _ in
                started = true
                return ""
            }
        }
        beforeSelection.cancel()
        do {
            _ = try await beforeSelection.value
            throw QError("Cancelled capture started selection.")
        } catch is CancellationError {}
        try check(!started, "cancel before capture must not start the command")
        let aborted = root.appendingPathComponent("aborted.png")
        let cancelledWrite = Task {
            try await QScreenImage.save(original, name: "aborted", ext: "png") { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return aborted
            }
        }
        do {
            _ = try await cancelledWrite.value
            throw QError("Cancelled export completed.")
        } catch is CancellationError {}
        try check(!fm.fileExists(atPath: aborted.path), "no cancelled PNG export")
        let desktop = subtitle(0, scale: 2)
        let started4K = ContinuousClock.now
        let shot4K = try await QScreenImage.capture(interactive: false) { _, args in
            try await QScreenImage.png(desktop).write(to: URL(fileURLWithPath: args.last!))
            return ""
        }
        let saved4K = try await QScreenImage.save(shot4K.png, name: "Desktop", ext: "png", destination: path)
        let elapsed = ContinuousClock.now - started4K
        try check(shot4K.preview.width == 3840 && shot4K.preview.height == 2160 &&
                  (try Data(contentsOf: saved4K)) == shot4K.png, "lossless 4K capture to export")
        print("Synthetic 3840×2160 desktop PNG encoding, preview and save in \(elapsed).")
        print("Screenshot: simulated selection and main display commands. Verified 7680 px export, 6144 px preview, alpha, colour, orientation, truncation, collision and cancellation cleanup.")
    }

    @MainActor static func recognition(_ root: URL) async throws {
        let all = textImage(["NORTH 2486", "SOUTH 7352"])
        let file = root.appendingPathComponent("OCR Ž.png")
        try await QScreenImage.png(all).write(to: file)
        let local = try await QScreenImage.load(file)
        let auto = try await QScreenImage.recognize(local)
        let rows = auto.uppercased().components(separatedBy: .newlines)
        try check(rows.count == 2 && rows[0].contains("2486") && rows[1].contains("7352"), "line order: \(auto)")

        let size = CGSize(width: local.width / 2, height: local.height / 2)
        let clipped = QScreenRegion.clipped(from: CGPoint(x: 441.2, y: 133.4), to: CGPoint(x: 41, y: 42), in: size)
        try check(clipped == CGRect(x: 41, y: 42, width: 401, height: 92), "reverse drag and pixel alignment")
        let top = QScreenRegion.clipped(from: CGPoint(x: 920, y: size.height / 2), to: CGPoint(x: -10, y: -15), in: size)
        let region = QScreenRegion(display: 0, size: size, rect: top)
        let config = try region.configuration(scale: 2)
        try check(config.width == local.width && config.height == local.height / 2 && config.sourceRect == top &&
                  !config.showsCursor, "Retina capture configuration")
        let full = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let retina = try QScreenRegion(display: 0, size: full.size, rect: full).configuration(scale: 2)
        try check(retina.width == 2880 && retina.height == 1620 && retina.queueDepth == 3 &&
                  retina.minimumFrameInterval.seconds == 0.2 && !retina.capturesAudio && !retina.captureMicrophone,
                  "Retina memory budget, cadence and silent video")
        let area = config.sourceRect.applying(CGAffineTransform(scaleX: 2, y: 2))
        let first = local.cropping(to: area)!
        let last = local.cropping(to: area.offsetBy(dx: 0, dy: area.height))!
        let empty = QScreenRegion(display: 0, size: size, rect: .zero)
        let beyond = QScreenRegion(display: 0, size: size, rect: top.offsetBy(dx: 2, dy: 0))
        try check((try? empty.configuration(scale: 2)) == nil && (try? beyond.configuration(scale: 2)) == nil
                  && (try? region.configuration(scale: .nan)) == nil, "reject empty or invalid crop before capture")

        let vision = await QReaderLanguage.choices(translates: false)
        try check(vision.contains(where: { $0.id == "en" }), "Vision language list")
        let german = try await QScreenImage.recognize(textImage(["GRÜNE WIESE 8217"], dark: true), language: "de-AT")
        let normalized = german.folding(options: [.diacriticInsensitive], locale: Locale(identifier: "de")).uppercased()
        try check(normalized.contains("GRUNE") && normalized.contains("8217"), "German dark mode OCR: \(german)")
        let text = try await QScreenImage.save(Data(german.utf8), name: "OCR", ext: "txt") { _, _ in
            root.appendingPathComponent("OCR.txt")
        }
        try check(try String(contentsOf: text, encoding: .utf8) == german, "Unicode OCR export")
        let blank = textImage([])
        let frames = [first, first, last, blank]
        var readings = [String](), changes = [Bool](), starts = [ContinuousClock.Instant]()
        let loop = Task { @MainActor in
            try await QScreenLiveReader.scan(language: "en", every: .milliseconds(80), frame: {
                guard starts.count < frames.count else { throw CancellationError() }
                starts.append(.now)
                return frames[starts.count - 1]
            }, receive: { _, text, changed in
                changes.append(changed)
                readings.append(text)
            })
        }
        do {
            try await loop.value
            throw QError("Expected live cancellation.")
        } catch is CancellationError {}
        try check(changes == [true, true, true] && readings.last == "", "deduplication and blank frame")
        try check(readings[0].contains("2486") && !readings[0].contains("7352") &&
                  readings[1].contains("7352") && !readings[1].contains("2486"), "selected area only")
        try check(starts.count == 4 && starts[3] - starts[0] >= .milliseconds(220), "respect frame cadence")
        var published = false
        let stopped = Task { @MainActor in
            try await QScreenLiveReader.scan(language: "en", frame: {
                withUnsafeCurrentTask { $0?.cancel() }
                return first
            }, receive: { _, _, _ in published = true })
        }
        do {
            try await stopped.value
            throw QError("Expected cancelled OCR.")
        } catch is CancellationError {}
        try check(!published, "cancelled frame must not reach results or live copy")
        print("OCR: Vision recognized ordered English lines, cropped 2× pixels and German dark-mode text. Duplicate suppression, blank, cancellation and UTF-8 export passed.")
    }

    static func subtitle(_ index: Int, scale: Int) -> CGImage {
        let c = canvas(1920 * scale, 1080 * scale)
        c.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        c.setFillColor(red: 0.11, green: 0.16, blue: 0.21, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let font = CTFontCreateWithName("Helvetica" as CFString, 28, nil)
        let rows = ["Meet me at the railway station.", "The train is almost here.", "We need to hurry.",
                    "The green train leaves from gate \(index == 0 ? 4168 : 7852)."]
        for (row, value) in rows.enumerated() {
            let line = NSAttributedString(string: value, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.97, alpha: 1)
            ])
            c.textPosition = CGPoint(x: 366 + index * 22, y: 264 - row * 46)
            CTLineDraw(CTLineCreateWithAttributedString(line), c)
        }
        return c.makeImage()!
    }

    static func buffer(_ image: CGImage) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, nil, &result) == kCVReturnSuccess,
              let result, CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess else {
            throw QError("Failed to build a BGRA fixture.")
        }
        defer { CVPixelBufferUnlockBaseAddress(result, []) }
        let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let c = CGContext(data: CVPixelBufferGetBaseAddress(result), width: image.width, height: image.height,
                          bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(result),
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: format)!
        c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return result
    }

    @MainActor static func liveFrames() async throws {
        // Feed synthetic BGRA buffers through the production frame queue.
        // Neither the stream nor a display is opened during this test.
        let frames = QScreenFrames()
        frames.accept(.started, try buffer(textImage([])))
        frames.accept(.complete, try buffer(colours(width: 128, height: 64)))
        frames.accept(.idle, nil)
        frames.delivery.continuation.finish()
        var iterator = frames.delivery.stream.makeAsyncIterator()
        let last = try await iterator.next()
        let end = try await iterator.next()
        try check(last?.width == 128 && end == nil, "only the latest buffered frame survives a burst")
        try check(pixel(last!, 8, 8) == [255, 0, 0, 255] && pixel(last!, 120, 8) == [0, 0, 255, 255],
                  "BGRA stream pixel order")
        let replacing = QScreenFrames()
        var updates = replacing.delivery.stream.makeAsyncIterator()
        replacing.accept(.complete, try buffer(last!))
        let old = try await updates.next()!
        try check(!replacing.superseded(old), "retain a static initial frame during model startup")
        replacing.accept(.complete, try buffer(textImage([])))
        try check(replacing.superseded(old), "detect when a long model startup has missed a newer frame")
        let paused = QScreenFrames()
        paused.accept(.blank, nil)
        var stopped = paused.delivery.stream.makeAsyncIterator()
        var failed = false
        do { _ = try await stopped.next() } catch is QError { failed = true }
        try check(failed, "stop when display sharing ends")
        let idle = QScreenFrames()
        let waiting = Task {
            var iterator = idle.delivery.stream.makeAsyncIterator()
            return try await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(25))
        let stop = ContinuousClock.now
        waiting.cancel()
        try check(try await waiting.value == nil && ContinuousClock.now - stop < .seconds(1), "stop while idle")

        for scale in [1, 2] {
            let stream = QScreenFrames()
            var iterator = stream.delivery.stream.makeAsyncIterator()
            var sent = 0, recognized = [String]()
            let start = ContinuousClock.now
            do {
                try await QScreenLiveReader.scan(language: "en", frame: {
                    if sent == 3 { throw CancellationError() }
                    // Render two identical frames independently before changing the text.
                    stream.accept(.complete, try buffer(subtitle(sent / 2, scale: scale)))
                    sent += 1
                    guard let image = try await iterator.next() else { throw QError("Missing video frame.") }
                    return image
                }, receive: { _, text, _ in recognized.append(text) })
            } catch is CancellationError {}
            try check(recognized.count == 2 && recognized[0].contains("4168") && recognized[1].contains("7852"),
                      "skip static frames and read moving subtitles at \(scale)×")
            print("Live OCR at \(1920 * scale)×\(1080 * scale) read both subtitle changes in \(ContinuousClock.now - start).")
        }
    }

    @MainActor static func translation(_ root: URL) async throws {
        let catalog = await QReaderLanguage.choices(translates: true)
        try check(Set(catalog.map(\.id)).count == catalog.count, "distinct translation languages")
        try check(QReaderLanguage.match(.init(identifier: "de-AT"), in: ["fr-FR", "de-DE"]) == "de-DE", "OCR dialect fallback")
        try check(QReaderLanguage.match(.init(identifier: "zh-HK"), in: ["zh-Hans", "zh-Hant"]) == "zh-Hant" &&
                  QReaderLanguage.match(.init(identifier: "zh-TW"), in: ["zh-Hans"]) == nil, "retain writing system")
        let options = ["en", "de", "zz"].map { QReaderLanguage(code: .init(identifier: $0)) }
        let phrase = "The green house is near the river."
        let recognized = try await QScreenImage.recognize(textImage([phrase]), language: "en-GB")
        try check(recognized.lowercased().contains("green house") && recognized.lowercased().contains("river"),
                  "OCR before translation: \(recognized)")
        try check(QReaderTranslation(text: " \n ", source: "", target: "de", choices: options) == nil &&
                  QReaderTranslation(text: phrase, source: "de", target: "de", choices: options) == nil &&
                  QReaderTranslation(text: phrase, source: "absent", target: "de", choices: options) == nil, "invalid requests")
        let request = QReaderTranslation(text: " \n\(recognized)\n ", source: "en", target: "de", choices: options)!
        let auto = QReaderTranslation(text: phrase, source: "", target: "de", choices: options)!
        let unsupported = QReaderTranslation(text: phrase, source: "en", target: "zz", choices: options)!
        try check(request.text == recognized && auto.from == nil, "trim source and auto-detect")
        let status = try await unsupported.availability()
        try check(status == .unsupported, "unsupported language")
        try check(auto.waitForNewText(after: TranslationError.unableToIdentifyLanguage)
                  && auto.waitForNewText(after: TranslationError.unsupportedLanguagePairing)
                  && !request.waitForNewText(after: TranslationError.unsupportedLanguagePairing)
                  && !auto.waitForNewText(after: TranslationError.internalError), "temporary and permanent translation errors")
        var state = QReaderTranslationState()
        state.begin(auto)
        state.cancel()
        state.begin(request)
        try check(!state.finish(auto) && state.pending?.id == request.id, "late completion can't clear a newer request")
        try check(state.finish(request) && state.pending == nil, "clear failed request")
        let chat = ["Meet me at the railway station.", "The train is almost here.", "We need to hurry.",
                    "The green train leaves from gate 4168."]
        func lines(_ rows: [String]) -> QReaderTranslation {
            QReaderTranslation(text: rows.joined(separator: "\n"), source: "en", target: "de", choices: options)!
        }
        let original = lines(chat)
        let last = "The green train leaves from gate 7852."
        let updated = lines(chat.dropLast() + [last])
        let scrolled = lines(chat.dropFirst() + [last])
        let old = TranslationSession.Response(sourceLanguage: request.from!, targetLanguage: request.to,
                                              sourceText: original.text, targetText: "Eins\n\nZwei\nDrei\nVier")
        let combined = TranslationSession.Response(sourceLanguage: request.from!, targetLanguage: request.to,
                                                   sourceText: original.text, targetText: "Nur eine Zeile")
        try check(updated.newLines(after: old)?.remaining == last &&
                  scrolled.newLines(after: old)?.translated == ["Zwei", "Drei", "Vier"] &&
                  updated.newLines(after: combined) == nil, "changed or scrolling rows and fallback for merged lines")
        state.enqueue(original)
        state.enqueue(auto)
        state.enqueue(updated)
        state.enqueue(scrolled)
        try check(state.pending?.id == original.id && state.queue.map(\.id) == [updated.id, scrolled.id],
                  "bound live translation backlog while keeping the newest changes")
        try check(state.finish(original, with: old) && state.pending?.id == updated.id &&
                  state.response?.targetText == old.targetText, "retain subtitle while the next translation runs")
        state.cancel()
        try check(state.pending == nil && state.queue.isEmpty && !state.finish(updated), "stop and drop buffered translations")
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await request.availability()
        }
        do {
            _ = try await cancelled.value
            throw QError("Cancelled language check succeeded.")
        } catch is CancellationError {}
        print("Translation: \(catalog.count) system languages. Validated OCR input, dialect and script handling, unavailable languages, transient failures, cancellation and stale responses.")
        #if compiler(>=6.2)
        if #available(macOS 26.0, *), try await request.availability() == .installed {
            let session = TranslationSession(installedSource: request.from!, target: request.to)
            guard !session.canRequestDownloads, await session.isReady else {
                print("Skipping translation because an offline session is unavailable.")
                return
            }
            try check(try await auto.availability() == .installed, "automatic English language identification")
            // A brief frame with no identifiable language must not break the
            // next translation in a live conversation.
            let punctuation = QReaderTranslation(text: "!", source: "", target: "de", choices: options)!
            state.begin(punctuation)
            do {
                _ = try await punctuation.perform(using: session)
                throw QError("The recognizer incorrectly translated punctuation.")
            } catch {
                try check(punctuation.waitForNewText(after: error) && state.finish(punctuation),
                          "recover after a fragment with no language")
            }
            state.begin(request)
            let answer = try await request.perform(using: session)
            let translated = answer.targetText.lowercased()
            try check(translated.contains("haus") && translated.contains("fluss"), "German content: \(answer.targetText)")
            try check(state.finish(request, with: answer) && state.pending == nil && state.response?.targetText == answer.targetText,
                      "translation result lifecycle")
            let saved = try await QScreenImage.save(Data(answer.targetText.utf8), name: "Translation", ext: "txt") { _, _ in
                root.appendingPathComponent("Reply.txt")
            }
            try check(try String(contentsOf: saved, encoding: .utf8) == answer.targetText, "translated text export")
            let first = try await original.perform(using: session)
            let started = ContinuousClock.now
            let next = try await updated.perform(using: session, previous: first)
            try check(next.sourceText == updated.text && next.targetText.contains("7852") &&
                      !next.targetText.contains("4168") && next.targetText.lowercased().contains("zug"),
                      "updated conversation in German: \(next.targetText)")
            print("Updated the last line of a four-line conversation in \(ContinuousClock.now - started).")
            state.begin(auto)
            try check(state.response == nil && !state.finish(request, with: answer), "discard stale translation output")
            do {
                _ = try await unsupported.perform(using: session)
                throw QError("Unexpected translation for an unsupported language.")
            } catch TranslationError.unsupportedLanguagePairing {}
            print("Offline Apple Translation passed. Recovered from punctuation, translated English OCR to German, verified house/river meaning and saved text. Downloads disabled.")
            return
        }
        #endif
        print("Skipping live translation. No installed English/German pair or offline-only session API.")
    }
}
