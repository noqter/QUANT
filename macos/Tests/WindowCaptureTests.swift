// Opt in with macos/test.py /path/to/QUANT.app --only WindowCaptureTests.
// Set QUANT_MOTION_SECONDS=8 for a motion benchmark at 30 and 60 fps.
// Capture a generated offscreen panel, without a microphone or system
// audio. A GUI login is required. No display-wide fallback or permission prompt.
import AppKit
import AVFoundation
import ScreenCaptureKit

@MainActor private final class WindowRecordingDelegate: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    let output: CaptureRecording

    init(_ output: CaptureRecording) { self.output = output }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.output.complete(error: nil) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.output.complete(error: error) }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.output.complete(error: error) }
    }
}

// Keep each generated source outside every attached display. The panel is
// transparent and non-activating even before its off-screen position is checked.
private final class FixturePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    static func hidden(size: NSSize) throws -> FixturePanel {
        guard let left = NSScreen.screens.map({ $0.frame.minX }).min() else { throw QError("No display.") }
        let rect = NSRect(origin: NSPoint(x: left - 4096 - size.width, y: 80), size: size)
        let panel = FixturePanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isExcludedFromWindowsMenu = true
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        panel.setFrame(rect, display: false)
        return panel
    }

    func requireIsolation() throws {
        guard !isKeyWindow, !isMainWindow, level.rawValue < Int(CGWindowLevelForKey(.desktopWindow)),
              NSScreen.screens.allSatisfy({ !$0.frame.intersects(frame) }) else {
            alphaValue = 0
            close()
            throw QError("The test panel could not be isolated.")
        }
    }

    func ownedFilter() async throws -> SCContentFilter {
        try requireIsolation()
        let content = try await SCShareableContent.currentProcess
        guard let own = content.windows.first(where: { $0.windowID == CGWindowID(windowNumber) }),
              own.owningApplication?.processID == getpid() else {
            throw QError("Could not identify the fixture window in the current process.")
        }
        return SCContentFilter(desktopIndependentWindow: own)
    }

    func displayOffscreen() throws {
        try requireIsolation()
        orderBack(nil)
        try requireIsolation()
        alphaValue = 1
        contentView?.needsDisplay = true
    }
}

@main @MainActor enum WindowCaptureTests {
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        if let argument = ProcessInfo.processInfo.environment["QUANT_MOTION_SECONDS"] {
            guard let seconds = Int(argument), (4...30).contains(seconds) else {
                throw QError("Choose 4 to 30 seconds per recording.")
            }
            try await motionRun(root, seconds: seconds)
            return
        }

        let window = try FixturePanel.hidden(size: NSSize(width: 580, height: 270))
        window.backgroundColor = NSColor(srgbRed: 0.02, green: 0.12, blue: 0.15, alpha: 1)
        let label = NSTextField(labelWithString: "QUANT CHECK 103")
        label.font = NSFont.systemFont(ofSize: 41, weight: .semibold)
        label.alignment = .center
        label.textColor = .white
        label.frame = NSRect(x: 0, y: 134, width: 580, height: 60)
        window.contentView?.addSubview(label)
        let bar = NSView(frame: NSRect(x: 34, y: 76, width: 42, height: 15))
        bar.wantsLayer = true
        bar.layer?.backgroundColor = NSColor.systemMint.cgColor
        window.contentView?.addSubview(bar)
        try window.displayOffscreen()
        defer { window.close() }

        func show(_ count: Int, moving: Bool) async throws {
            for i in 0..<count {
                try window.requireIsolation()
                if moving {
                    bar.frame.size.width = 20 + 498 * CGFloat(i + 1) / CGFloat(count)
                    label.stringValue = "QUANT CHECK 103 · " + String(i)
                    label.needsDisplay = true
                    window.contentView?.needsDisplay = true
                }
                window.displayIfNeeded()
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        try await show(5, moving: false)
        let filter = try await window.ownedFilter()
        var settings = CaptureSettings()
        settings.window = true
        settings.audio = .none
        settings.maxEdge = 1080
        settings.cursor = false
        settings.history = 5
        let config = try settings.configuration(for: filter, replay: false)
        config.ignoreGlobalClipSingleWindow = true
        precondition(!config.captureMicrophone && !config.capturesAudio)
        for mode in ["static", "moving"] {
            let file = CaptureRecording(destination: root.appendingPathComponent(mode + ".mp4"))
            let handler = WindowRecordingDelegate(file)
            let stream = SCStream(filter: filter, configuration: config, delegate: handler)
            let record = SCRecordingOutput(configuration: file.configuration, delegate: handler)
            try stream.addRecordingOutput(record)
            try await stream.startCapture()
            defer { withExtendedLifetime((handler, stream, record)) {} }
            let start = CMClockGetTime(CMClockGetHostTimeClock())
            file.markStarted(at: start)
            try await show(41, moving: mode == "moving")
            let stop = CMClockGetTime(CMClockGetHostTimeClock())
            file.markStopped(at: stop)
            try await stream.stopCapture()
            guard let url = try await file.finalize(started: true) else { throw QError("No recording was finalized.") }
            if let warning = file.warning { throw QError(warning) }
            try await verify(url, minimum: (stop - start).seconds - 0.16)

            if mode == "static" {
                let image: CGImage
                do {
                    image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                } catch let error as SCStreamError where error.code == .internalError {
                    // A fully offscreen window can be rejected by the one-shot
                    // screenshot API. Keep the fixture hidden and use its real
                    // recorded frame for the PNG and OCR checks in that case.
                    print("SCScreenshotManager declined the offscreen window. Testing OCR on the recorded frame.")
                    let decoder = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                    image = try await decoder.image(at: CMTime(value: 1, timescale: 2)).image
                }
                let png = try await QScreenImage.save(try await QScreenImage.png(image), name: "Test", ext: "png",
                                                     destination: { _, _ in root.appendingPathComponent("target.png") })
                let text = try await QScreenImage.recognize(try await QScreenImage.load(png), language: "en-US")
                guard text.contains("QUANT"), text.contains("103") else { throw QError("Window OCR did not match.") }
                print("Own window PNG and Vision OCR passed at \(image.width) × \(image.height).")
            }

            let replay = try settings.configuration(for: filter, replay: true)
            replay.ignoreGlobalClipSingleWindow = true
            precondition(!replay.captureMicrophone && !replay.capturesAudio)
            let clips = try CaptureReplay(width: replay.width, height: replay.height, settings: settings,
                                          progress: { _ in }, failed: { print("Replay error:", $0) })
            let replayStream = SCStream(filter: filter, configuration: replay, delegate: nil)
            try replayStream.addStreamOutput(clips, type: .screen, sampleHandlerQueue: clips.queue)
            try await replayStream.startCapture()
            try await show(52, moving: mode == "moving")
            clips.freeze()
            try await replayStream.stopCapture()
            let snapshot = try await clips.snapshot()
            await clips.close()
            let destination = root.appendingPathComponent(mode + "-clip.mp4")
            try await snapshot.write(to: destination)
            try await verify(destination, minimum: 2)
        }
    }

    static func verify(_ url: URL, minimum: Double) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard try await asset.loadTracks(withMediaType: .audio).isEmpty,
              let track = try await asset.loadTracks(withMediaType: .video).first,
              let last = track.makeSampleCursor(presentationTimeStamp: duration),
              (last.presentationTimeStamp + last.currentSampleDuration).seconds >= minimum else {
            throw QError("Unexpected track timing or audio in " + url.lastPathComponent)
        }
        let decoder = AVAssetImageGenerator(asset: asset)
        decoder.maximumSize = CGSize(width: 320, height: 160)
        let frame = try await decoder.image(at: CMTime(seconds: minimum, preferredTimescale: 600))
        guard frame.image.width > 0 else { throw QError("Missing video frame.") }
        print("\(url.lastPathComponent) passed, \(duration.seconds) seconds.")
    }
}

private final class MotionView: NSView {
    var frameID = 0
    var draws = 0

    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        draws += 1
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.setFillColor(red: 0.02, green: 0.12, blue: 0.15, alpha: 1)
        context.fill(bounds)
        let w = bounds.width, h = bounds.height
        for row in 0..<18 {
            context.setFillColor(red: 0.2, green: 0.5 + CGFloat(row % 3) * 0.2, blue: 0.7, alpha: 1)
            let x = w * CGFloat((frameID * (row + 1) + row * 83) % 1200) / 1200
            context.fill(CGRect(x: x, y: CGFloat(row) * h / 18, width: w / 7, height: h / 23))
        }
        // Every submitted picture has an independently decodable 15-bit ID and a white reference bar.
        for bit in 0..<16 {
            let on = ((frameID << 1) | 1) & (1 << bit) != 0
            context.setFillColor(gray: on ? 1 : 0, alpha: 1)
            context.fill(CGRect(x: CGFloat(bit) * w / 16, y: h * 0.46, width: w / 16, height: h * 0.08))
        }
    }
}

extension WindowCaptureTests {
    // Paint faster than the target. Each frame carries its own counter, so
    // repeating the last picture cannot masquerade as additional motion.
    static func motionRun(_ root: URL, seconds: Int) async throws {
        let size = NSSize(width: 960, height: 540)
        let window = try FixturePanel.hidden(size: size)
        let view = MotionView(frame: NSRect(origin: .zero, size: size))
        window.contentView = view
        try window.displayOffscreen()
        defer { window.close() }

        func render(_ id: Int) throws {
            try window.requireIsolation()
            view.frameID = id
            view.needsDisplay = true
            window.displayIfNeeded()
            CATransaction.flush()
        }
        try render(0)
        try await Task.sleep(for: .milliseconds(150))
        let filter = try await window.ownedFilter()
        for fps in [30, 60] {
            for replay in [false, true] {
                try render(0)
                try await Task.sleep(for: .milliseconds(60))
                let options = CaptureSettings(window: true, cursor: false, fps: fps, audio: .none, history: seconds + 2)
                let config = try options.configuration(for: filter, replay: replay)
                config.ignoreGlobalClipSingleWindow = true
                precondition(!config.captureMicrophone && !config.capturesAudio)
                let name = (replay ? "replay" : "record") + "-\(fps)"
                let destination = root.appendingPathComponent(name + ".mp4")
                let file = CaptureRecording(destination: destination)
                let handler = WindowRecordingDelegate(file)
                let stream = SCStream(filter: filter, configuration: config, delegate: handler)
                let record = SCRecordingOutput(configuration: file.configuration, delegate: handler)
                var buffer: CaptureReplay?
                if replay {
                    let sink = try CaptureReplay(width: config.width, height: config.height, settings: options,
                                                 progress: { _ in }, failed: { print("Replay failure:", $0) })
                    try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
                    buffer = sink
                } else {
                    try stream.addRecordingOutput(record)
                }
                try await stream.startCapture()
                defer { withExtendedLifetime((handler, stream, record)) {} }
                let origin = CMClockGetTime(CMClockGetHostTimeClock())
                file.markStarted(at: origin)
                let start = ContinuousClock.now
                var count = 0
                let drawBase = view.draws
                var save: Task<Double, Error>?
                while true {
                    let time = (CMClockGetTime(CMClockGetHostTimeClock()) - origin).seconds
                    if time >= Double(seconds) { break }
                    count += 1
                    try render(count)
                    if let buffer, save == nil, time > Double(seconds) / 2 {
                        let stamp = ProcessInfo.processInfo.systemUptime
                        save = Task {
                            let snapshot = try await buffer.snapshot()
                            try await snapshot.write(to: root.appendingPathComponent(name + "-mid.mp4"))
                            return ProcessInfo.processInfo.systemUptime - stamp
                        }
                    }
                    let beat = (time * 120).rounded(.down) + 1
                    try await Task.sleep(until: start.advanced(by: .seconds(beat / 120)), clock: .continuous)
                }
                let draws = view.draws - drawBase
                let stop = CMClockGetTime(CMClockGetHostTimeClock())
                file.markStopped(at: stop)
                buffer?.freeze()
                if let buffer { try stream.removeStreamOutput(buffer, type: .screen) }
                else { try stream.removeRecordingOutput(record) }
                try await stream.stopCapture()
                if let buffer {
                    let snapshot = try await buffer.snapshot()
                    await buffer.close()
                    try await snapshot.write(to: destination)
                } else {
                    guard try await file.finalize(started: true) == destination else { throw QError("Missing MP4.") }
                }
                let latency = (CMClockGetTime(CMClockGetHostTimeClock()) - stop).seconds
                let saveLatency = try await save?.value ?? 0
                let elapsed = (stop - origin).seconds
                print(String(format: "%@ %dx%d source=%.1ffps elapsed=%.3fs stop+save=%.1fms midSave=%.1fms",
                             name, config.width, config.height, Double(draws) / elapsed, elapsed,
                             latency * 1000, saveLatency * 1000))
                try await analyzeMotion(destination, fps: fps, submitted: count, seconds: elapsed)
            }
        }
    }

    nonisolated static func analyzeMotion(_ file: URL, fps: Int, submitted: Int, seconds: Double) async throws {
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration).seconds
        guard try await asset.loadTracks(withMediaType: .audio).isEmpty,
              let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw QError("Missing silent motion video.")
        }
        let reader = try AVAssetReader(asset: asset)
        let decoder = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        decoder.alwaysCopiesSampleData = false
        reader.add(decoder)
        guard reader.startReading() else { throw reader.error ?? QError("Cannot decode motion.") }
        var times = [Double]()
        var previous = -1
        var frames = 0
        while let sample = decoder.copyNextSampleBuffer() {
            guard let image = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { throw QError("Missing Y plane.") }
            let w = CVPixelBufferGetWidthOfPlane(image, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let row = CVPixelBufferGetHeightOfPlane(image, 0) / 2
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var word = 0
            for bit in 0..<16 {
                if bytes[row * stride + (bit * 2 + 1) * w / 32] > 128 { word |= 1 << bit }
            }
            let id = word >> 1
            guard word & 1 == 1, (previous...submitted).contains(id) else {
                throw QError("Unreadable or out-of-order motion marker.")
            }
            frames += 1
            if previous != id { times.append(sample.presentationTimeStamp.seconds) }
            previous = id
        }
        guard reader.status == .completed, times.count > 1, abs(duration - seconds) < 0.6 else {
            throw QError("The motion file is incomplete.")
        }
        // Include any freeze at the end, even if the container duration looks right.
        let gaps = zip([0] + times, times + [duration]).map { $1 - $0 }.sorted()
        let p95 = gaps[Int(Double(gaps.count - 1) * 0.95)]
        let stalls = gaps.filter { $0 > 0.100 }.count
        let actual = Double(times.count) / seconds
        let longest = gaps.last ?? 0
        print(String(format: "  media=%.3fs frames=%d unique=%d fps=%.2f p95=%.1fms max=%.1fms stalls100=%d",
                     duration, frames, times.count, actual, p95 * 1000, longest * 1000, stalls))
        // The window server may throttle an offscreen source. Report this
        // separately from the frame order, duration and data-integrity checks.
        if actual < Double(fps) * 0.6 || longest >= 0.5 {
            print("Slow motion sample. Check the offscreen source and system load.")
        }
    }
}
