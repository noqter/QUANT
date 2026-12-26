import AppKit
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit
import SwiftUI
import Translation
import UniformTypeIdentifiers
import Vision

struct ScreenPanel: View {
    let id: String

    var body: some View {
        if id == "screenshot" {
            QScreenshotView()
        } else {
            QReaderView(translates: id == "translate")
        }
    }
}

// Decode and recognize away from the UI thread. ImageIO applies camera orientation
// and bounds the working image without changing the saved screenshot bytes.
enum QScreenImage {
    // ImageIO can render part of a truncated PNG and still report success.
    // A PNG must end with the zero-length IEND chunk and its fixed CRC.
    private static let pngEnd = Data([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])

    private static func decode(_ source: CGImageSource?, tail: () throws -> Data) throws -> CGImage {
        guard let source else { throw QError("Could not read the image.") }
        if CGImageSourceGetType(source) as String? == UTType.png.identifier,
           try tail() != pngEnd {
            throw QError("The PNG is incomplete. Capture the image again or choose a different file.")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 6144,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw QError("Could not read the image. Try a PNG, JPEG or HEIC file.")
        }
        return image
    }

    static func load(_ file: URL) async throws -> CGImage {
        try Task.checkCancellation()
        guard file.isFileURL else { throw QError("Choose a local image.") }
        return try decode(CGImageSourceCreateWithURL(file as CFURL, nil)) {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard size >= pngEnd.count else { return Data() }
            try handle.seek(toOffset: size - UInt64(pngEnd.count))
            return try handle.read(upToCount: pngEnd.count) ?? Data()
        }
    }

    static func load(_ bytes: Data) async throws -> CGImage {
        try Task.checkCancellation()
        return try decode(CGImageSourceCreateWithData(bytes as CFData, nil)) { bytes.suffix(pngEnd.count) }
    }

    static func recognize(_ image: CGImage, language: String = "") async throws -> String {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if !language.isEmpty,
           let supported = QReaderLanguage.match(Locale.Language(identifier: language),
                                                  in: try request.supportedRecognitionLanguages()) {
            request.recognitionLanguages = [supported]
        } else {
            request.automaticallyDetectsLanguage = true
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } onCancel: {
            request.cancel()
        }
        try Task.checkCancellation()
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func save(_ bytes: Data, name: String, ext: String,
                     destination: (String, String) throws -> URL = Q.uniqueOutput) async throws -> URL {
        try Task.checkCancellation()
        let output = try destination(name, ext)
        try Task.checkCancellation()
        try bytes.write(to: output, options: .withoutOverwriting)
        return output
    }

    static func hex(_ colour: NSColor) -> String? {
        guard let rgb = colour.usingColorSpace(.sRGB) else { return nil }
        let channels = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
        guard channels.allSatisfy(\.isFinite) else { return nil }
        return "#" + channels.map {
            String(format: "%02X", Int((min(1, max(0, $0)) * 255).rounded()))
        }.joined()
    }

    static func png(_ image: CGImage) async throws -> Data {
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw QError("Could not create a PNG file.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw QError("Could not encode the image.") }
        return data as Data
    }

    // Only the system capture tool handles the click or drag and window selection.
    // Avoid a temporary image in a shared folder and remove it even on cancellation.
    typealias Command = (String, [String]) async throws -> String
    typealias Still = (png: Data, preview: CGImage)

    static func capture(interactive: Bool, run: Command = Q.run) async throws -> Still {
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("QUANT-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appendingPathComponent("Screen.png")
        do {
            _ = try await run("/usr/sbin/screencapture", ["-x", "-t", "png", interactive ? "-i" : "-m", file.path])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw QError("Capture cancelled or unavailable. Check Screen Recording access in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        guard fm.fileExists(atPath: file.path) else {
            throw QError("No image returned. Try selecting again without holding Control.")
        }
        let bytes = try Data(contentsOf: file)
        guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw QError("The screen capture did not return a PNG.")
        }
        let preview = try await load(bytes)
        try Task.checkCancellation()
        return (bytes, preview)
    }

    @MainActor static func take(interactive: Bool, window: NSWindow?, run: Command = Q.run) async throws -> Still {
        let opacity = window?.alphaValue ?? 1
        window?.alphaValue = 0
        defer { window?.alphaValue = opacity }
        try await Task.sleep(for: .milliseconds(180))
        return try await capture(interactive: interactive, run: run)
    }
}

private struct QScreenshotView: View {
    @State private var autoSave = true
    @State private var autoCopy = false
    @State private var delay = 0
    @State private var png: Data?
    @State private var preview: CGImage?
    @State private var file: URL?
    @State private var swatch: NSColor?
    @State private var hex = ""
    @State private var message = ""
    @State private var problem = ""
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Button { shoot(interactive: true) } label: {
                            Label("Select area or window", systemImage: "viewfinder")
                        }.buttonStyle(.borderedProminent)
                        Button { shoot(interactive: false) } label: {
                            Label("Main display", systemImage: "display")
                        }
                        Button { sample() } label: { Label("Pick colour", systemImage: "eyedropper") }
                    }
                    Text("Drag to capture an area. Press Space to switch to a window or Esc to cancel.")
                        .foregroundStyle(.secondary)
                    Divider()
                    HStack(spacing: 18) {
                        Toggle("Save PNG", isOn: $autoSave)
                        Toggle("Copy to clipboard", isOn: $autoCopy)
                        Spacer()
                        Stepper("Delay \(delay) s", value: $delay, in: 0...10)
                            .fixedSize()
                    }
                    if !autoCopy && !autoSave {
                        Text("Preview only. You can save or copy the image afterwards.").foregroundStyle(.secondary)
                    }
                }.padding(8)
            }.disabled(job != nil)
            if job != nil || !message.isEmpty {
                HStack {
                    if job != nil { ProgressView().controlSize(.small) }
                    Text(message).foregroundStyle(.secondary)
                    if job != nil {
                        Spacer()
                        Button("Cancel") { job?.cancel() }
                    }
                }
            }
            if !problem.isEmpty {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            if let swatch {
                HStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: swatch)).frame(width: 38, height: 30)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.5)))
                    Text(hex).monospaced().textSelection(.enabled)
                    Spacer()
                    Button("Copy hex") { Q.copy(hex); message = "Colour copied." }
                }
            }
            if let preview, let png {
                Image(preview, scale: 1, label: Text("Screenshot preview"))
                    .resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 250)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                HStack {
                    Button("Copy image") { copy(png) }
                    if file == nil {
                        Button("Save PNG") { start { try await save(png) } }
                    }
                }.disabled(job != nil)
                if let file { ResultFile(url: file) }
            }
        }
        .onDisappear { job?.cancel() }
    }

    private func start(_ operation: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        problem = ""
        message = ""
        job = Task {
            defer { job = nil }
            do { try await operation() }
            catch {
                message = ""
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func shoot(interactive: Bool) {
        let window = NSApp.keyWindow
        start {
            for second in stride(from: delay, to: 0, by: -1) {
                message = "Starting capture in \(second) s…"
                try await Task.sleep(for: .seconds(1))
            }
            message = "Taking screenshot…"
            let (data, image) = try await QScreenImage.take(interactive: interactive, window: window)
            try Task.checkCancellation()
            png = data
            preview = image
            file = nil
            message = "Screenshot ready."
            if autoSave {
                do { try await save(data) }
                catch { problem = error.localizedDescription }
            }
            try Task.checkCancellation()
            if autoCopy { copy(data) }
        }
    }

    private func save(_ data: Data) async throws {
        file = try await QScreenImage.save(data, name: "Screenshot", ext: "png")
        message = "Screenshot saved."
    }

    private func copy(_ data: Data) {
        let board = NSPasteboard.general
        board.clearContents()
        if board.setData(data, forType: .png) {
            message = "Screenshot copied."
        } else {
            problem = "Could not copy the screenshot. Save the PNG or try again."
        }
    }

    private func sample() {
        start {
            guard let colour = await NSColorSampler().sample(), let value = QScreenImage.hex(colour) else { return }
            try Task.checkCancellation()
            swatch = colour
            hex = value
            if autoCopy { Q.copy(hex) }
            message = autoCopy ? "Colour copied." : "Colour ready."
        }
    }
}

// The live selection is a transparent, local window. It does not need a full
// display snapshot, global mouse events or Accessibility permission.
struct QScreenRegion {
    let display: CGDirectDisplayID
    let size: CGSize
    let rect: CGRect

    static func clipped(from start: CGPoint, to end: CGPoint, in size: CGSize) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(end.x - start.x), height: abs(end.y - start.y))
            .integral.intersection(CGRect(origin: .zero, size: size))
    }

    func configuration(scale: CGFloat) throws -> SCStreamConfiguration {
        // Large Retina regions still get more than one sample per logical
        // point. Limit queued pixel memory without reducing normal text crops.
        let density = min(scale, max(1, 2880 / max(rect.width, rect.height)))
        guard !rect.isEmpty, CGRect(origin: .zero, size: size).contains(rect),
              scale.isFinite, scale > 0,
              let width = Int(exactly: (rect.width * density).rounded()), width > 0,
              let height = Int(exactly: (rect.height * density).rounded()), height > 0 else {
            throw QError("Choose a valid area on one display.")
        }
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        config.width = width
        config.height = height
        config.showsCursor = false
        config.streamName = "QUANT Live Reader"
        config.minimumFrameInterval = CMTime(value: 1, timescale: QScreenLiveReader.rate)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = false
        config.captureMicrophone = false
        return config
    }
}

private final class QScreenRegionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    private var callback: ((QScreenRegion?) -> Void)?
    private weak var original: NSWindow?
    private var originalAlpha: CGFloat = 1

    init(screen: NSScreen, display: CGDirectDisplayID, completion: @escaping (QScreenRegion?) -> Void) {
        let size = screen.frame.size
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        callback = completion
        original = NSApp.keyWindow
        originalAlpha = original?.alphaValue ?? 1
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = false
        backgroundColor = .clear
        level = .popUpMenu
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        setFrame(screen.frame, display: false)
        let canvas = QScreenRegionCanvas(frame: CGRect(origin: .zero, size: size))
        canvas.selected = { [weak self] rect in
            self?.finish(QScreenRegion(display: display, size: size, rect: rect))
        }
        contentView = canvas
    }

    func present() {
        original?.alphaValue = 0
        makeKeyAndOrderFront(nil)
    }

    func finish(_ region: QScreenRegion? = nil) {
        guard let action = callback else { return }
        callback = nil
        original?.alphaValue = originalAlpha
        orderOut(nil)
        action(region)
    }

    override func resignKey() {
        super.resignKey()
        finish()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish() } else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { finish() }
}

private final class QScreenRegionCanvas: NSView {
    override var isFlipped: Bool { true }
    var selected: ((CGRect) -> Void)?
    private var start: CGPoint?
    private var area: CGRect = .zero

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func rightMouseDown(with event: NSEvent) { window?.cancelOperation(nil) }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        area = .zero
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        area = QScreenRegion.clipped(from: start, to: convert(event.locationInWindow, from: nil), in: bounds.size)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        start = nil
        if area.width >= 8 && area.height >= 8 { selected?(area) }
        else { area = .zero; needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let shade = NSBezierPath(rect: bounds)
        if !area.isEmpty { shade.appendRect(area) }
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.33).setFill()
        shade.fill()
        if !area.isEmpty {
            NSColor.systemMint.setStroke()
            NSBezierPath(rect: area).stroke()
        } else {
            let text = NSAttributedString(string: "Drag over text to start live reading   ·   Esc to cancel",
                                          attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                       .foregroundColor: NSColor.white])
            let label = CGRect(x: bounds.midX - text.size().width / 2, y: 58,
                               width: text.size().width, height: text.size().height)
            NSColor.black.withAlphaComponent(0.78).setFill()
            NSBezierPath(roundedRect: label.insetBy(dx: -16, dy: -10), xRadius: 10, yRadius: 10).fill()
            text.draw(in: label)
        }
    }
}

// A stream changes only when screen content changes. Keep one waiting frame
// while Vision works, and copy pixels off the capture queue's IOSurfaces so
// an expanded preview or a slow first recognition cannot block the display.
final class QScreenFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let delivery = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let queue = DispatchQueue(label: "quant.ocr.frames", qos: .userInitiated)
    private let lock = NSLock()
    private var latest: ObjectIdentifier?

    func superseded(_ frame: CGImage) -> Bool {
        lock.withLock { latest != ObjectIdentifier(frame) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        delivery.continuation.finish(throwing: error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        accept(status, sample.imageBuffer)
    }

    func accept(_ status: SCFrameStatus, _ buffer: CVPixelBuffer?) {
        switch status {
        case .idle: return
        case .started, .complete:
            guard let buffer else { return }
            guard let image = Self.copyFrame(buffer) else {
                delivery.continuation.finish(throwing: QError("Could not read the selected screen area."))
                return
            }
            lock.withLock { latest = ObjectIdentifier(image) }
            delivery.continuation.yield(image)
        default:
            delivery.continuation.finish(throwing: QError("Screen sharing stopped. Choose the area again."))
        }
    }

    private static func copyFrame(_ buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let address = CVPixelBufferGetBaseAddress(buffer),
              let pixels = CGDataProvider(data: Data(bytes: address, count: stride * height) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: format), provider: pixels,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

struct QScreenLiveReader {
    static let rate: Int32 = 5
    let region: QScreenRegion
    let filter: SCContentFilter
    let config: SCStreamConfiguration

    init(_ region: QScreenRegion) async throws {
        self.region = region
        try Task.checkCancellation()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw QError("Live capture unavailable. Check Screen Recording access in System Settings → Privacy & Security.")
        }
        guard let display = content.displays.first(where: { $0.displayID == region.display }) else {
            throw QError("The chosen display is no longer available.")
        }
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        config = try region.configuration(scale: CGFloat(filter.pointPixelScale))
    }

    @MainActor func read(language: String, receive: (CGImage, String, Bool) -> Void) async throws {
        try Task.checkCancellation()
        let frames = QScreenFrames()
        let stream = SCStream(filter: filter, configuration: config, delegate: frames)
        try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: frames.queue)
        try await stream.startCapture()
        // Stop the underlying capture immediately, even when Vision is still
        // loading its model and cannot return control to the scan loop yet.
        frames.delivery.continuation.onTermination = { [weak stream] _ in
            stream?.stopCapture { _ in }
        }
        defer { withExtendedLifetime(stream) { frames.delivery.continuation.finish() } }
        let first = Task {
            try await Task.sleep(for: .seconds(8))
            frames.delivery.continuation.finish(throwing: QError("No screen frames arrived. Check Screen Recording access and try again."))
        }
        defer { first.cancel() }
        var iterator = frames.delivery.stream.makeAsyncIterator()
        try await withTaskCancellationHandler {
            try await Self.scan(language: language, every: .zero, frame: {
                guard let image = try await iterator.next() else { throw CancellationError() }
                first.cancel()
                guard CGDisplayBounds(region.display).size == region.size else {
                    throw QError("Display layout changed. Select the live area again.")
                }
                return image
            }, superseded: frames.superseded, receive: receive)
        } onCancel: { frames.delivery.continuation.finish() }
    }

    // A window elsewhere on this display may change while this region stays
    // static. Compare all pixels off the main actor, including small glyphs.
    private static func samePixels(_ a: CGImage, _ b: CGImage) async -> Bool {
        if a === b { return true }
        guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow,
              a.bitmapInfo == b.bitmapInfo, a.bitsPerPixel == b.bitsPerPixel,
              let lhs = a.dataProvider?.data, let rhs = b.dataProvider?.data else { return false }
        return CFEqual(lhs, rhs)
    }

    @MainActor static func scan(language: String, every interval: Duration = .milliseconds(1000 / Int(rate)),
                                frame: () async throws -> CGImage,
                                superseded: (CGImage) -> Bool = { _ in false },
                                receive: (CGImage, String, Bool) -> Void) async throws {
        var previous: String?
        var lastFrame: CGImage?
        var first = true
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            let deadline = clock.now.advanced(by: interval)
            let image = try await frame()
            if let lastFrame, await samePixels(lastFrame, image) {
                if interval > .zero { try await clock.sleep(until: deadline) }
                continue
            }
            let started = clock.now
            let recognized = try await QScreenImage.recognize(image, language: language)
            try Task.checkCancellation()
            // A cold model load can outlast an entire subtitle. Skip just
            // that first stale result, even if a busy scene keeps changing.
            if first {
                first = false
                if clock.now - started > .seconds(1), superseded(image) { continue }
            }
            lastFrame = image
            receive(image, recognized, previous != recognized)
            previous = recognized
            if interval > .zero { try await clock.sleep(until: deadline) }
        }
    }
}

// A user-enabled caption remains click-through and never takes key focus from
// the app being read. Put it at the opposite edge from the selected text.
private final class QScreenCaptions: NSPanel {
    init(screen: NSScreen, region: QScreenRegion) {
        let visible = screen.visibleFrame
        let width = min(780, visible.width * 0.85)
        let y = region.rect.midY > region.size.height / 2 ? visible.maxY - 134 : visible.minY + 28
        let frame = CGRect(x: visible.midX - width / 2, y: y, width: width, height: 106)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        hasShadow = false
        backgroundColor = .clear
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    func show(_ text: String) {
        let label = Text(text).font(.system(size: 21, weight: .medium))
            .lineLimit(3).truncationMode(.head).multilineTextAlignment(.center)
            .foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 10)
            .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        contentView = NSHostingView(rootView: label)
        orderFrontRegardless()
    }
}

struct QReaderLanguage: Identifiable {
    let code: Locale.Language
    var id: String { code.minimalIdentifier }
    var name: String { Locale(identifier: "en").localizedString(forIdentifier: id) ?? id }

    static func match(_ wanted: Locale.Language, in supported: [String]) -> String? {
        if let match = supported.first(where: { Locale.Language(identifier: $0).isEquivalent(to: wanted) }) {
            return match
        }
        // Translation offers more regional variants than Vision. Respect
        // script differences, e.g. Traditional versus Simplified Chinese.
        return supported.first {
            let candidate = Locale.Language(identifier: $0)
            return candidate.languageCode == wanted.languageCode && candidate.script == wanted.script
        }
    }

    static func choices(translates: Bool) async -> [Self] {
        let languages: [Locale.Language]
        if translates {
            languages = await LanguageAvailability().supportedLanguages
        } else {
            let recognition = VNRecognizeTextRequest()
            recognition.recognitionLevel = .accurate
            languages = ((try? recognition.supportedRecognitionLanguages()) ?? [])
                .map { Locale.Language(identifier: $0) }
        }
        var seen = Set<String>()
        return languages.map { Self(code: $0) }.filter { seen.insert($0.id).inserted }
            .sorted { $0.name < $1.name }
    }
}

// One SwiftUI translation session per changed passage. Its lifetime also bounds
// the system download sheet, and changing tools removes the pending request.
struct QReaderTranslation: Identifiable {
    let id = UUID()
    let text: String
    let from: Locale.Language?
    let to: Locale.Language

    init?(text: String, source: String, target: String, choices: [QReaderLanguage]) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, source != target, let to = choices.first(where: { $0.id == target }) else { return nil }
        let from = choices.first(where: { $0.id == source })
        guard source.isEmpty || from != nil else { return nil }
        self.text = value
        self.from = from?.code
        self.to = to.code
    }

    func availability() async throws -> LanguageAvailability.Status {
        try Task.checkCancellation()
        let languages = LanguageAvailability()
        let status: LanguageAvailability.Status
        if let from {
            status = await languages.status(from: from, to: to)
        } else {
            status = try await languages.status(for: text, to: to)
        }
        try Task.checkCancellation()
        return status
    }

    // Reuse already translated chat rows only when the previous translation
    // preserved the line boundaries. Support both appending and scrolling.
    func newLines(after previous: TranslationSession.Response) -> (translated: [String], remaining: String)? {
        guard previous.targetLanguage.isEquivalent(to: to),
              from?.isEquivalent(to: previous.sourceLanguage) != false else { return nil }
        let old = previous.sourceText.split(whereSeparator: \.isNewline)
        let translated = previous.targetText.split(whereSeparator: \.isNewline)
        let current = text.split(whereSeparator: \.isNewline)
        guard old.count == translated.count, !old.isEmpty, !current.isEmpty else { return nil }
        var count = zip(old, current).prefix { $0 == $1 }.count
        var start = 0
        for n in stride(from: min(old.count, current.count), to: count, by: -1) {
            if old.suffix(n).elementsEqual(current.prefix(n)) {
                count = n
                start = old.count - n
                break
            }
        }
        guard count > 0 else { return nil }
        let remaining = current.dropFirst(count).joined(separator: "\n")
        if from == nil && !remaining.isEmpty && remaining.count < 8 { return nil }
        return (translated[start..<(start + count)].map(String.init), remaining)
    }

    func perform(using session: TranslationSession,
                 previous: TranslationSession.Response? = nil) async throws -> TranslationSession.Response {
        guard try await availability() != .unsupported else { throw TranslationError.unsupportedLanguagePairing }
        if let previous, let rows = newLines(after: previous) {
            let extra = rows.remaining.isEmpty ? nil : try await session.translate(rows.remaining)
            try Task.checkCancellation()
            if extra?.sourceLanguage.isEquivalent(to: previous.sourceLanguage) != false {
                let translated = rows.translated + (extra.map { [$0.targetText] } ?? [])
                return TranslationSession.Response(sourceLanguage: previous.sourceLanguage, targetLanguage: to,
                                                   sourceText: text, targetText: translated.joined(separator: "\n"))
            }
        }
        let result = try await session.translate(text)
        try Task.checkCancellation()
        return result
    }

    // Short chat fragments, punctuation or a sentence in the target language
    // should not terminate live reading. A new passage can be translatable.
    func waitForNewText(after error: Error) -> Bool {
        switch error {
        case TranslationError.nothingToTranslate: return true
        case TranslationError.unableToIdentifyLanguage, TranslationError.unsupportedSourceLanguage,
             TranslationError.unsupportedLanguagePairing: return from == nil
        default: return false
        }
    }
}

struct QReaderTranslationState {
    private(set) var pending: QReaderTranslation?
    private(set) var response: TranslationSession.Response?
    private(set) var queue = [QReaderTranslation]()

    mutating func begin(_ request: QReaderTranslation) {
        queue.removeAll()
        pending = request
        response = nil
    }

    // Keep scanning during translation. Absorb short bursts, then favor the
    // newest subtitles over an increasingly delayed replay of old text.
    mutating func enqueue(_ request: QReaderTranslation) {
        guard pending != nil else { pending = request; return }
        if queue.count == 2 { queue.removeFirst() }
        queue.append(request)
    }

    mutating func cancel() {
        pending = nil
        queue.removeAll()
    }

    mutating func finish(_ request: QReaderTranslation, with response: TranslationSession.Response? = nil) -> Bool {
        guard pending?.id == request.id else { return false }
        pending = queue.isEmpty ? nil : queue.removeFirst()
        if let response { self.response = response }
        return true
    }
}

private struct QReaderView: View {
    let translates: Bool
    @State private var choices: [QReaderLanguage] = []
    @State private var source = ""
    @State private var target = ""
    @State private var languagesLoaded = false
    @State private var text = ""
    @State private var preview: CGImage?
    @State private var file: URL?
    @State private var live = false
    @State private var preparingLive = false
    @State private var copyChanges = false
    @State private var showCaptions = false
    @State private var captions: QScreenCaptions?
    @State private var hideCaption: Task<Void, Never>?
    @State private var message = ""
    @State private var problem = ""
    @State private var job: Task<Void, Never>?
    @State private var picker: QScreenRegionPanel?
    @State private var translation = QReaderTranslationState()

    private var pending: QReaderTranslation? { translation.pending }
    private var output: String { translation.response?.targetText ?? "" }
    private var detected: String {
        guard let language = translation.response?.sourceLanguage else { return "" }
        return QReaderLanguage.match(language, in: choices.map(\.id)) ?? ""
    }
    private var busy: Bool { job != nil || picker != nil || pending != nil }
    private var badPair: Bool { translates && (target.isEmpty || target == source) }
    private var result: String { translates ? output : text }
    private var reverseCode: String { source.isEmpty ? detected : source }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    languageControls
                    HStack {
                        Button { capture() } label: { Label("Select area", systemImage: "viewfinder") }
                            .buttonStyle(.borderedProminent)
                        Button { selectLive() } label: { Label("Live area…", systemImage: "livephoto") }
                        Button("Open image…") { chooseFile() }
                        Button("Paste image") { paste() }
                    }.disabled(badPair)
                    Text("Drag over text or press Space to select a window. Live reads changes up to \(QScreenLiveReader.rate) times per second. Select just the text for faster results.")
                        .font(.callout).foregroundStyle(.secondary)
                    if translates {
                        Toggle("Show live subtitles over other windows on this display", isOn: $showCaptions)
                    } else {
                        Toggle("Copy new text to the clipboard during live reading", isOn: $copyChanges)
                    }
                }.padding(8)
            }.disabled(busy)
            status
            if translates || !text.isEmpty || preview != nil { sourceEditor }
            if !output.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Translation").font(.headline)
                            Spacer()
                            Button("Copy translation") { copyResult() }
                            Button("Save text") { export() }.disabled(busy)
                        }
                        Text(output).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(6)
                }
            }
            if let file { ResultFile(url: file) }
            if translates {
                Text("Apple Translation works on this Mac. macOS may ask to download language packs.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .background {
            if let current = pending {
                Color.clear
                    .translationTask(source: current.from, target: current.to) { session in
                        await translate(current, session: session)
                    }
                    .id(current.id)
            }
        }
        .task {
            let languages = await QReaderLanguage.choices(translates: translates)
            guard !Task.isCancelled else { return }
            choices = languages
            languagesLoaded = true
            if translates {
                target = QReaderLanguage.match(Locale.current.language, in: languages.map(\.id))
                    ?? languages.first(where: { $0.id == "en" })?.id ?? languages.first?.id ?? ""
                if languages.isEmpty { problem = "No translation languages are available on this Mac." }
            }
        }
        .onDisappear { if busy { stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            if live || picker != nil { stop() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in
            if live || picker != nil { stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            if live || picker != nil { stop() }
        }
    }

    @ViewBuilder private var languageControls: some View {
        HStack {
            Picker(translates ? "From" : "Text language", selection: $source) {
                Text("Auto-detect").tag("")
                ForEach(choices) { Text($0.name).tag($0.id) }
            }.onChange(of: source) { resetOutput() }
            if translates {
                Button {
                    let previous = target
                    target = reverseCode
                    source = previous
                    if !output.isEmpty { text = output; preview = nil }
                    resetOutput()
                } label: { Image(systemName: "arrow.left.arrow.right") }
                .help("Swap languages").accessibilityLabel("Swap languages")
                .disabled(reverseCode.isEmpty || target.isEmpty)
                Picker("To", selection: $target) {
                    if choices.isEmpty { Text(languagesLoaded ? "Unavailable" : "Loading…").tag("") }
                    ForEach(choices) { Text($0.name).tag($0.id) }
                }.onChange(of: target) { resetOutput() }
            }
        }
        if translates && !target.isEmpty && target == source {
            Text("Choose two different languages.").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var status: some View {
        if busy || !message.isEmpty {
            HStack {
                if live {
                    Label("Live", systemImage: "record.circle.fill").foregroundStyle(.red)
                    if preparingLive || pending != nil { ProgressView().controlSize(.small) }
                } else if busy { ProgressView().controlSize(.small) }
                Text(message).foregroundStyle(.secondary)
                if busy {
                    Spacer()
                    Button(live ? "Stop live" : "Cancel") { stop() }
                }
            }
        }
        if !problem.isEmpty {
            Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        }
    }

    private var sourceEditor: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(translates ? "Text or reply" : "Recognized text").font(.headline)
                    if source.isEmpty, let language = choices.first(where: { $0.id == detected }) {
                        Text(language.name).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if translates {
                        Button("Translate") { requestTranslation() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(busy || badPair || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("Copy text") { copyResult() }.disabled(text.isEmpty)
                        Button("Save text") { export() }.disabled(busy || text.isEmpty)
                    }
                    Button("Clear") {
                        preview = nil
                        text = ""
                        resetOutput()
                    }.disabled(busy || (text.isEmpty && preview == nil))
                }
                TextEditor(text: Binding(get: { text }, set: { text = $0; resetOutput() }))
                    .scrollContentBackground(.hidden).padding(5).frame(height: translates ? 90 : 135)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.25)))
                    .accessibilityLabel(translates ? "Text to translate" : "Recognized text")
                    .disabled(busy)
                if let preview {
                    DisclosureGroup("Source image") {
                        Image(preview, scale: 1, label: Text("Image used for recognition")).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 180)
                        HStack {
                            Text("\(preview.width) × \(preview.height) px").foregroundStyle(.secondary)
                            Spacer()
                            Button("Read again") { start { try await read(preview) } }.disabled(badPair)
                            Button("Save preview PNG") {
                                start {
                                    let data = try await QScreenImage.png(preview)
                                    file = try await QScreenImage.save(data, name: "OCR", ext: "png")
                                    message = "Image saved."
                                }
                            }
                        }.disabled(busy)
                    }
                }
            }.padding(6)
        }
    }

    private func resetOutput() {
        hideCaption?.cancel()
        captions?.orderOut(nil)
        translation = QReaderTranslationState()
        file = nil
        message = ""
        problem = ""
    }

    private func copyResult() {
        Q.copy(result)
        message = "Text copied."
    }

    private func export() {
        let data = Data(result.utf8)
        start {
            file = try await QScreenImage.save(data, name: translates ? "Translation" : "OCR", ext: "txt")
            message = "Text saved."
        }
    }

    private func start(liveMode: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        live = liveMode
        preparingLive = liveMode
        problem = ""
        message = ""
        job = Task {
            defer {
                if liveMode { translation.cancel() }
                live = false
                preparingLive = false
                job = nil
            }
            do { try await action() }
            catch {
                if !Task.isCancelled {
                    message = ""
                    problem = error.localizedDescription
                }
            }
        }
    }

    private func stop() {
        picker?.finish()
        hideCaption?.cancel()
        captions?.orderOut(nil)
        translation.cancel()
        job?.cancel()
        message = live ? "Live reading stopped." : "Cancelled."
        live = false
    }

    private func capture() {
        let window = NSApp.keyWindow
        start {
            let capture = try await QScreenImage.take(interactive: true, window: window)
            try await read(capture.preview)
        }
    }

    private func chooseFile() {
        Q.pickFile([.image]) { file in
            start { try await read(QScreenImage.load(file)) }
        }
    }

    private func paste() {
        let board = NSPasteboard.general
        guard let data = board.data(forType: .png) ?? board.data(forType: .tiff) else {
            problem = "Copy an image first, or choose Open image."
            return
        }
        start { try await read(QScreenImage.load(data)) }
    }

    private func selectLive() {
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main,
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            problem = "Could not identify this display."
            return
        }
        picker = QScreenRegionPanel(screen: screen, display: display.uint32Value) { region in
            picker = nil
            guard let region else { return }
            start(liveMode: true) {
                message = "Preparing live reading…"
                let reader = try await QScreenLiveReader(region)
                try Task.checkCancellation()
                if translates && showCaptions { captions = QScreenCaptions(screen: screen, region: region) }
                defer { hideCaption?.cancel(); captions?.orderOut(nil); captions = nil }
                message = "Starting Apple Vision. The first run may take a little longer…"
                try await reader.read(language: source) { image, value, changed in
                    if preparingLive { resetOutput(); preparingLive = false }
                    if changed {
                        preview = image
                        publish(value)
                    }
                }
            }
        }
        picker?.present()
    }

    private func read(_ image: CGImage) async throws {
        message = "Reading text…"
        let recognized = try await QScreenImage.recognize(image, language: source)
        try Task.checkCancellation()
        preview = image
        publish(recognized)
    }

    private func publish(_ recognized: String) {
        text = recognized
        if live && translates {
            hideCaption?.cancel()
            if let request = QReaderTranslation(text: recognized, source: source, target: target, choices: choices) {
                translation.enqueue(request)
                message = "Translating…"
            } else if pending == nil {
                clearCaptionAfterPause()
            }
            return
        }
        resetOutput()
        if text.isEmpty {
            message = live ? "Waiting for text…" : "No text found. Try a closer view or a different language."
        } else if translates {
            requestTranslation()
        } else {
            if live && copyChanges { Q.copy(text) }
            message = live ? "Watching for changes." : "Text ready to copy or edit."
        }
    }

    private func requestTranslation() {
        guard let request = QReaderTranslation(text: text, source: source, target: target, choices: choices) else { return }
        resetOutput()
        message = "Translating…"
        translation.begin(request)
    }

    private func clearCaptionAfterPause() {
        message = "Waiting for text…"
        hideCaption?.cancel()
        hideCaption = Task {
            do { try await Task.sleep(for: .milliseconds(1300)) } catch { return }
            captions?.orderOut(nil)
        }
    }

    private func translate(_ request: QReaderTranslation, session: TranslationSession) async {
        guard pending?.id == request.id else { return }
        do {
            let response = try await request.perform(using: session, previous: live ? translation.response : nil)
            try Task.checkCancellation()
            guard translation.finish(request, with: response) else { return }
            if live {
                captions?.show(response.targetText.split(whereSeparator: \.isNewline).joined(separator: "\n"))
                message = pending == nil ? "Watching for changes." : "Translating…"
                if pending == nil && text.isEmpty { clearCaptionAfterPause() }
            } else { message = "Translation ready." }
        } catch {
            guard translation.finish(request) else { return }
            if error is CancellationError || Task.isCancelled {
                translation.cancel()
                job?.cancel()
                message = "Translation cancelled."
                return
            }
            if live && request.waitForNewText(after: error) {
                if pending == nil { clearCaptionAfterPause() }
                return
            }
            translation.cancel()
            job?.cancel()
            message = ""
            if case TranslationError.unsupportedLanguagePairing = error {
                problem = request.from == nil
                    ? "The text may already be in the target language. Choose the source language or a different target."
                    : "This language pair isn't supported. Choose a different source or target language."
            } else if case TranslationError.unableToIdentifyLanguage = error {
                problem = "Choose the source language or enter a longer passage."
            } else {
                problem = "Translation stopped. Check the installed language packs. \(error.localizedDescription)"
            }
        }
    }
}
