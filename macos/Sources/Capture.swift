import SwiftUI
import ScreenCaptureKit
import AVFoundation
import VideoToolbox
import Carbon.HIToolbox

enum CaptureAudio: String, CaseIterable {
    case none = "None"
    case system = "System audio"
    case microphone = "Microphone"
    case both = "System + microphone"

    var usesSystem: Bool { self == .system || self == .both }
    var usesMicrophone: Bool { self == .microphone || self == .both }
}

struct CaptureSettings {
    var window = false
    var cursor = true
    var maxEdge = 1920
    var fps = 30
    var audio = CaptureAudio.system
    var history = 30
    var limitMinutes = 0

    func authorizeAudio(requestMicrophone: () async -> Bool) async throws {
        try Task.checkCancellation()
        guard audio.usesMicrophone else { return }
        let allowed = await requestMicrophone()
        try Task.checkCancellation()
        guard allowed else {
            throw QError("Allow microphone access in System Settings → Privacy & Security, or choose another audio source.")
        }
    }

    static func message(for error: Error) -> String {
        switch (error as? SCStreamError)?.code {
        case .userDeclined:
            return "Screen sharing was denied. Select a source again or check screen recording access in System Settings → Privacy & Security."
        case .failedToStartMicrophoneCapture:
            return "The microphone is unavailable. Check the input device and microphone access, or choose another audio source."
        case .failedToStartAudioCapture:
            return "System audio is unavailable. Check recording access or choose another audio source."
        default:
            return error.localizedDescription
        }
    }

    func configuration(for filter: SCContentFilter, replay: Bool) throws -> SCStreamConfiguration {
        try configuration(size: filter.contentRect.size, density: CGFloat(filter.pointPixelScale), replay: replay)
    }

    func configuration(size: CGSize, density: CGFloat, replay: Bool) throws -> SCStreamConfiguration {
        guard size.width.isFinite, size.height.isFinite, min(size.width, size.height) > 0,
              density.isFinite, density > 0 else {
            throw QError("This source has no visible area. Choose a different window or display.")
        }
        let scale = min(density, CGFloat(maxEdge) / max(size.width, size.height))
        let config = SCStreamConfiguration()
        config.width = Int(size.width * scale) & ~1
        config.height = Int(size.height * scale) & ~1
        guard min(config.width, config.height) >= 16 else {
            throw QError("This window is too small to record. Enlarge it and try again.")
        }
        config.streamName = replay ? "QUANT Clipping" : "QUANT Recording"
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.showsCursor = cursor
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.capturesAudio = audio.usesSystem
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = audio.usesMicrophone
        if replay {
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.queueDepth = 5
        }
        return config
    }
}

// ScreenCaptureKit may announce stream stop before it closes the output. Keep
// the incomplete file out of the library, and publish only a finished movie.
@MainActor final class CaptureRecording {
    private enum Completion {
        case success, failed(Error), timeout
    }

    let configuration: SCRecordingOutputConfiguration
    private let destination: URL
    private let staging: URL
    private var outcome: Completion?
    private var waiter: CheckedContinuation<Void, Never>?
    private var finalizing = false
    private(set) var warning: String?
    var finished: Bool { outcome != nil }
    private var startTime: CMTime?
    private var elapsed: CMTime?

    init(destination: URL) {
        self.destination = destination
        staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".recording-\(UUID().uuidString).mp4")
        configuration = SCRecordingOutputConfiguration()
        configuration.outputURL = staging
        configuration.outputFileType = .mp4
        configuration.videoCodecType = .h264
    }

    func markStarted(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        guard startTime == nil, time.isNumeric else { return }
        startTime = time
    }

    func markStopped(at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        guard let startTime, elapsed == nil, time.isNumeric, time > startTime else { return }
        elapsed = CMTimeConvertScale(time - startTime, timescale: 600, method: .roundHalfAwayFromZero)
    }

    func complete(error: Error?) {
        resolve(error.map(Completion.failed) ?? .success)
    }

    private func resolve(_ result: Completion) {
        guard !finished else { return }
        outcome = result
        waiter?.resume()
        waiter = nil
    }

    func finalize(started: Bool, timeout: Duration = .seconds(10)) async throws -> URL? {
        guard !finalizing else { throw QError("This recording is already being finalized.") }
        finalizing = true
        var cleanup = true
        defer {
            if cleanup { try? FileManager.default.removeItem(at: staging) }
        }
        if started && !finished {
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: timeout) } catch { return }
                self?.resolve(.timeout)
            }
            await withCheckedContinuation { waiter = $0 }
            timer.cancel()
        }
        guard let outcome else { return nil }
        if case .failed(let error) = outcome { throw error }
        let asset = AVURLAsset(url: staging)
        guard let duration = try? await asset.load(.duration), duration.isNumeric, duration.seconds > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
            if case .timeout = outcome { throw QError("The recorder did not confirm a finished movie.") }
            throw QError("The recorder returned a file without a playable video track.")
        }
        // A static screen may have no sample at the end of the session. Some
        // players ignore ScreenCaptureKit's longer track edit and stop early.
        // Copy compressed packets unchanged, extending only the last picture.
        let target = max(duration, elapsed ?? .zero)
        let extended = staging.deletingLastPathComponent().appendingPathComponent(".tail-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: extended) }
        var source = staging
        if let track = tracks.first, let cursor = track.makeSampleCursor(presentationTimeStamp: duration),
           (target - cursor.presentationTimeStamp - cursor.currentSampleDuration).seconds > 0.075 {
            do {
                let writer = try await CaptureMovieWriter(url: extended, recording: asset, end: target)
                try await writer.finish(start: .zero, end: target)
                source = extended
            } catch {
                warning = "The original recording was saved. Some players may shorten the last still frame. \(error.localizedDescription)"
            }
        }
        let file: URL
        if case .timeout = outcome {
            file = destination.deletingLastPathComponent().appendingPathComponent("Recovered recording-\(UUID().uuidString).mp4")
            warning = "macOS did not confirm completion. Check the recovered recording for missing footage."
        } else if FileManager.default.fileExists(atPath: destination.path) {
            file = destination.deletingLastPathComponent().appendingPathComponent("Recording-\(UUID().uuidString).mp4")
        } else {
            file = destination
        }
        do {
            try FileManager.default.moveItem(at: source, to: file)
            return file
        } catch {
            // This may be the only copy of a completed recording.
            cleanup = false
            throw QError("The finished recording could not be moved. Recover it at \(staging.path). \(error.localizedDescription)")
        }
    }
}

// Register only our own shortcut while the stream is active. No keyboard monitor
// or Accessibility permission is needed.
private final class CaptureShortcut {
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    private static let keyID = EventHotKeyID(signature: 0x51434c50, id: 1)

    init?(_ action: @escaping () -> Void) {
        self.action = action
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            var id = EventHotKeyID()
            guard let event, let context,
                  GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == CaptureShortcut.keyID.signature, id.id == CaptureShortcut.keyID.id else {
                return OSStatus(eventNotHandledErr)
            }
            let shortcut = Unmanaged<CaptureShortcut>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { [weak shortcut] in shortcut?.action() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr,
              RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey | cmdKey),
                                  Self.keyID, target, 0, &registration) == noErr else { return nil }
    }

    deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
}

struct CapturePanel: View {
    let id: String
    @StateObject private var capture = CaptureController()
    @State private var options = CaptureSettings()

    private var replay: Bool { id == "clipping" }

    @MainActor static func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        CaptureController.requestTermination(sender)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 20) {
                        Picker("Source", selection: $options.window) {
                            Text("Display").tag(false)
                            Text("Window").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 340, alignment: .leading)
                        Spacer()
                        Toggle("Show pointer", isOn: $options.cursor)
                    }
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                        GridRow {
                            Text("Max edge")
                            Picker("Maximum long edge", selection: $options.maxEdge) {
                                ForEach(replay ? [1280, 1920, 2560] : [1280, 1920, 2560, 3840], id: \.self) {
                                    Text("\($0) px").tag($0)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text("Frame rate")
                            Picker("Frame rate", selection: $options.fps) {
                                ForEach([24, 30, 60], id: \.self) { Text("Up to \($0) fps").tag($0) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        GridRow {
                            Text("Audio")
                            Picker("Audio", selection: $options.audio) {
                                ForEach(CaptureAudio.allCases, id: \.self) {
                                    Text($0.rawValue).tag($0)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if replay {
                                Text("History")
                                Picker("History", selection: $options.history) {
                                    ForEach([5, 10, 15, 30, 45, 60], id: \.self) { Text("\($0) seconds").tag($0) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text("Stop after")
                                Picker("Stop after", selection: $options.limitMinutes) {
                                    Text("Manual stop").tag(0)
                                    ForEach([1, 5, 15, 30, 60, 120], id: \.self) { Text("\($0) min").tag($0) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .labelsHidden()
                }
                .padding(8)
            }
            .disabled(capture.phase != .idle || capture.saving)

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        if capture.phase == .running {
                            Image(systemName: replay ? "clock.arrow.circlepath" : "record.circle.fill")
                                .foregroundStyle(replay ? Color.accentColor : .red)
                            if replay {
                                Text("Buffering  \(capture.buffered) of \(options.history) s").monospacedDigit()
                            } else {
                                Text("Recording")
                                Text(capture.started, style: .timer).monospacedDigit()
                            }
                        } else {
                            if capture.phase != .idle || capture.saving {
                                ProgressView().controlSize(.small)
                            }
                            Text(capture.saving ? "Saving clip…" : capture.phase.rawValue)
                        }
                        Spacer()
                        buttons
                    }
                    .font(.headline)
                    if replay && capture.phase == .running {
                        ProgressView(value: Double(capture.buffered), total: Double(options.history))
                            .accessibilityLabel("Replay buffer")
                    }
                    if capture.phase == .running {
                        if capture.shortcutAvailable {
                            Label(replay ? "Press ⌃⌥⌘S in any app to save a clip." : "Press ⌃⌥⌘S in any app to stop and save.",
                                  systemImage: "keyboard")
                        } else {
                            Text("The global shortcut is unavailable. Use the controls here.")
                        }
                        Text(replay
                             ? "Leaving this tool stops capture and clears unsaved history."
                             : "Leaving this tool stops and saves the recording.")
                            .foregroundStyle(.secondary)
                    } else if capture.phase == .idle {
                        Text(replay
                             ? "Choose a source in the macOS picker. Save a clip at any time. Buffering continues until you stop."
                             : "Choose a source in the macOS picker. Recording begins after you select it and grant any requested access.")
                            .foregroundStyle(.secondary)
                    }
                    if replay {
                        Text("Clips start on a keyframe. A full clip can be up to one second shorter than the selected history.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Image(systemName: "folder")
                        Text(Q.outputDirectory.path)
                            .truncationMode(.middle).lineLimit(1)
                        Spacer()
                        Text("MP4 · H.264")
                    }
                    .foregroundStyle(.secondary).font(.callout)
                }
                .padding(8)
            }
            if let message = capture.message {
                Label {
                    Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
            if let url = capture.saved { ResultFile(url: url) }
        }
        .onChange(of: id) { _, _ in capture.stop() }
        .onDisappear { capture.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            capture.stop()
        }
    }

    @ViewBuilder private var buttons: some View {
        switch capture.phase {
        case .idle:
            Button {
                capture.select(options, replay: replay)
            } label: {
                Label(replay ? "Start buffering" : "Start recording",
                      systemImage: replay ? "clock.arrow.circlepath" : "record.circle")
            }
            .buttonStyle(.borderedProminent).disabled(capture.saving)
        case .picking, .starting:
            Button("Cancel") { capture.stop() }
        case .running:
            if replay {
                Button("Stop") { capture.stop() }
                Button(capture.saving ? "Saving…" : "Save clip") { capture.saveClip() }
                    .buttonStyle(.borderedProminent).disabled(capture.saving || capture.buffered == 0)
            } else {
                Button("Stop and save") { capture.stop() }.buttonStyle(.borderedProminent)
            }
        case .stopping:
            EmptyView()
        }
    }
}

@MainActor
private final class CaptureController: NSObject, ObservableObject, SCContentSharingPickerObserver,
                                       SCStreamDelegate, SCRecordingOutputDelegate {
    enum Phase: String {
        case idle = "Ready"
        case picking = "Choose a source in macOS"
        case starting = "Starting capture…"
        case running = "Capturing"
        case stopping = "Finishing capture…"
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var started = Date()
    @Published private(set) var buffered = 0
    @Published private(set) var saving = false
    @Published private(set) var message: String?
    @Published private(set) var saved: URL?
    var shortcutAvailable: Bool { shortcut != nil }

    private var settings = CaptureSettings()
    private var replay = false
    private var generation = UUID()
    private var startup: Task<Void, Never>?
    private var limit: Task<Void, Never>?
    private var shortcut: CaptureShortcut?
    private var indicator: NSStatusItem?
    private var stream: SCStream?
    private var startRequested = false
    private var streamRunning = false
    private var recording: SCRecordingOutput?
    private var movie: CaptureRecording?
    private var buffer: CaptureReplay?
    private var stoppedExternally = false

    // The picker and global key are app-wide. Retain the active operation
    // through panel changes and defer a normal quit until the file is closed.
    private static var active: CaptureController?
    private static var pendingQuit: NSApplication?

    static func requestTermination(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard let active else { return .terminateNow }
        guard pendingQuit == nil else { return .terminateLater }
        pendingQuit = app
        active.stop()
        return .terminateLater
    }

    private func releaseIfFinished() {
        guard phase == .idle, !saving, Self.active === self else { return }
        Self.active = nil
        if let app = Self.pendingQuit {
            Self.pendingQuit = nil
            app.reply(toApplicationShouldTerminate: true)
        }
    }

    // Keep a visible Stop control outside the panel from the moment the stream
    // starts until shutdown finishes, including while its window is closing.
    private func markCapture() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        indicator = item
        let label = replay ? "Stop QUANT replay buffering" : "Stop and save the QUANT recording"
        item.button?.image = NSImage(systemSymbolName: replay ? "clock.arrow.circlepath" : "record.circle.fill",
                                     accessibilityDescription: label)
        item.button?.imagePosition = .imageLeading
        item.button?.title = replay ? " Clips" : " REC"
        item.button?.toolTip = label
        item.button?.setAccessibilityLabel(label)
        item.button?.target = self
        item.button?.action = #selector(stopFromMenu)
    }

    @objc private func stopFromMenu() { stop() }
    @objc private func hostWillClose(_ notification: Notification) { stop() }

    func select(_ settings: CaptureSettings, replay: Bool) {
        guard phase == .idle, !saving else { return }
        guard Self.active == nil else {
            message = "Another screen capture is still active or saving. Try again when it finishes."
            return
        }
        Self.active = self
        if let host = NSApp.mainWindow ?? NSApp.keyWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(hostWillClose(_:)),
                                                   name: NSWindow.willCloseNotification, object: host)
        }
        self.settings = settings
        self.replay = replay
        generation = UUID()
        message = nil
        saved = nil
        phase = .picking
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = settings.window ? [.singleWindow] : [.singleDisplay]
        configuration.allowsChangingSelectedContent = false
        let picker = SCContentSharingPicker.shared
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        picker.present(using: settings.window ? .window : .display)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            if self.phase == .picking { self.stop() }
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            guard self.phase == .picking else { return }
            self.message = CaptureSettings.message(for: error)
            self.stop()
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                         for stream: SCStream?) {
        Task { @MainActor in
            guard self.phase == .picking else { return }
            self.phase = .starting
            self.startup = Task { await self.start(filter) }
        }
    }

    private func start(_ filter: SCContentFilter) async {
        do {
            try await settings.authorizeAudio { await AVCaptureDevice.requestAccess(for: .audio) }
            try Task.checkCancellation()
            let config = try settings.configuration(for: filter, replay: replay)
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            self.stream = stream
            if replay {
                let current = generation
                let options = self.settings
                let width = config.width, height = config.height
                let progress: (Int) -> Void = { [weak self] seconds in
                    Task { @MainActor in
                        guard let self, self.generation == current, self.phase == .running else { return }
                        self.buffered = seconds
                    }
                }
                let failed: (String) -> Void = { [weak self] reason in
                    Task { @MainActor in
                        guard let self, self.generation == current, self.phase != .idle else { return }
                        self.message = reason
                        self.stop()
                    }
                }
                let buffer = try await Task.detached(priority: .userInitiated) {
                    try CaptureReplay(width: width, height: height, settings: options, progress: progress, failed: failed)
                }.value
                self.buffer = buffer
                try Task.checkCancellation()
                try stream.addStreamOutput(buffer, type: .screen, sampleHandlerQueue: buffer.queue)
                if settings.audio.usesSystem {
                    try stream.addStreamOutput(buffer, type: .audio, sampleHandlerQueue: buffer.queue)
                }
                if settings.audio.usesMicrophone {
                    try stream.addStreamOutput(buffer, type: .microphone, sampleHandlerQueue: buffer.queue)
                }
            } else {
                let destination = try Q.uniqueOutput("Recording", ext: "mp4")
                let file = CaptureRecording(destination: destination)
                movie = file
                let output = SCRecordingOutput(configuration: file.configuration, delegate: self)
                recording = output
                try stream.addRecordingOutput(output)
            }
            try Task.checkCancellation()
            markCapture()
            startRequested = true
            try await stream.startCapture()
            streamRunning = true
            movie?.markStarted()
            try Task.checkCancellation()
            started = Date()
            shortcut = CaptureShortcut { [weak self] in
                guard let self, self.phase == .running else { return }
                if self.replay { self.saveClip() } else { self.stop() }
            }
            phase = .running
            if !replay, settings.limitMinutes > 0 {
                let minutes = settings.limitMinutes
                limit = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(minutes * 60))
                    if !Task.isCancelled { self?.stop() }
                }
            }
        } catch {
            if !Task.isCancelled { message = CaptureSettings.message(for: error) }
            stop()
        }
    }

    func saveClip() {
        guard phase == .running, let buffer, !saving, buffered > 0 else { return }
        saving = true
        message = nil
        Task {
            defer {
                saving = false
                releaseIfFinished()
            }
            do {
                let snapshot = try await buffer.snapshot()
                let url = try Q.uniqueOutput("Clip", ext: "mp4")
                try await snapshot.write(to: url)
                saved = url
                if settings.audio.usesSystem && snapshot.audio.isEmpty ||
                    settings.audio.usesMicrophone && snapshot.microphone.isEmpty {
                    message = "Clip saved. One or more selected audio sources supplied no samples."
                }
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func stop() {
        guard phase != .idle, phase != .stopping else { return }
        movie?.markStopped()
        phase = .stopping
        limit?.cancel()
        limit = nil
        shortcut = nil
        startup?.cancel()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        indicator?.button?.title = " Stopping…"
        indicator?.button?.isEnabled = false
        buffer?.freeze()
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        // Keep the delegate alive through file finalization, even after the panel disappears.
        Task { [self] in
            await startup?.value
            startup = nil
            let wasRecording = streamRunning && recording != nil
            if let stream, startRequested, !stoppedExternally {
                // Detach sinks independently of stopCapture so an OS stop error
                // cannot keep appending to a file or filling the replay buffer.
                if let recording, movie?.finished == false { try? stream.removeRecordingOutput(recording) }
                if let buffer {
                    try? stream.removeStreamOutput(buffer, type: .screen)
                    if settings.audio.usesSystem { try? stream.removeStreamOutput(buffer, type: .audio) }
                    if settings.audio.usesMicrophone { try? stream.removeStreamOutput(buffer, type: .microphone) }
                }
                do { try await stream.stopCapture() }
                catch {
                    if !stoppedExternally, (error as? SCStreamError)?.code != .attemptToStopStreamState {
                        do { try await stream.stopCapture() }
                        catch { if message == nil { message = error.localizedDescription } }
                    }
                }
            }
            startRequested = false
            streamRunning = false
            stoppedExternally = false
            await buffer?.close()
            buffer = nil
            if let movie {
                do {
                    saved = try await movie.finalize(started: wasRecording)
                    if let warning = movie.warning { message = warning }
                } catch {
                    if message == nil { message = CaptureSettings.message(for: error) }
                }
            }
            stream = nil
            if let indicator { NSStatusBar.system.removeStatusItem(indicator) }
            indicator = nil
            recording = nil
            movie = nil
            buffered = 0
            phase = .idle
            releaseIfFinished()
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.stoppedExternally = true
            if self.phase != .stopping, (error as? SCStreamError)?.code != .userStopped {
                self.message = CaptureSettings.message(for: error)
            }
            self.stop()
        }
    }

    private func finish(_ output: SCRecordingOutput, error: Error?) {
        guard recording === output, let movie, !movie.finished else { return }
        movie.complete(error: error)
        stop()
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.finish(recordingOutput, error: nil) }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in self.finish(recordingOutput, error: error) }
    }
}

// ScreenCaptureKit delivers raw frames. Keep one surface for static scenes and
// hand every new image straight to VideoToolbox. Only compressed video and PCM
// audio enter the history. No replay data is written to disk before Save.
final class CaptureReplay: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "QUANT.replay.capture", qos: .userInitiated)
    private let history: CaptureHistory
    private let interval: CMTime
    private let historyDuration: Double
    private let audioMode: CaptureAudio
    private let failed: (String) -> Void
    private var encoder: VTCompressionSession?
    private var timer: DispatchSourceTimer?
    private var accepting = true
    private var image: CVPixelBuffer?
    private var lastSource = CMTime.invalid
    private var lastHost = CMTime.invalid
    private var lastEncoded = CMTime.invalid
    private var lastKey = CMTime.invalid

    init(width: Int, height: Int, settings: CaptureSettings,
         progress: @escaping (Int) -> Void, failed: @escaping (String) -> Void) throws {
        self.failed = failed
        interval = CMTime(value: 1, timescale: CMTimeScale(settings.fps))
        historyDuration = Double(settings.history)
        audioMode = settings.audio
        history = CaptureHistory(seconds: settings.history, interval: interval, progress: progress)
        super.init()
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { throw QError("Could not start the H.264 encoder (\(status)).") }
        let bitRate = min(14_000_000, max(2_000_000, width * height * settings.fps / 8))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            kVTCompressionPropertyKey_ExpectedFrameRate: settings.fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: settings.fps * 3 / 4,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0.75
        ]
        guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr,
              VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            throw QError("This capture size or frame rate is unavailable. Try a smaller size or lower frame rate.")
        }
        encoder = session
        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        tick.setEventHandler { [weak self] in self?.repeatStaticImage() }
        timer = tick
        tick.resume()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard accepting, encoder != nil, sample.isValid else { return }
        if type == .audio || type == .microphone {
            if image != nil { receiveAudio(sample, microphone: type == .microphone) }
            return
        }
        guard type == .screen,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let value = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: value) else { return }
        switch status {
        case .complete, .started:
            guard sample.dataReadiness == .ready, let image = sample.imageBuffer else { return }
            receive(image, at: sample.presentationTimeStamp)
        case .idle:
            break
        default:
            image = nil
            lastKey = .invalid
        }
    }

    func receive(_ buffer: CVPixelBuffer, at time: CMTime) {
        // A late frame must not replace the image used for subsequent idle frames.
        guard accepting, time.isNumeric, !lastSource.isNumeric || time > lastSource else { return }
        image = buffer
        lastSource = time
        lastHost = CMClockGetTime(CMClockGetHostTimeClock())
        encode(buffer, at: time)
    }

    func receiveAudio(_ sample: CMSampleBuffer, microphone: Bool = false) {
        guard accepting, microphone ? audioMode.usesMicrophone : audioMode.usesSystem,
              sample.isValid, sample.dataReadiness == .ready, sample.presentationTimeStamp.isNumeric else { return }
        history.appendAudio(sample, microphone: microphone)
    }

    private func repeatStaticImage() {
        guard accepting, lastHost.isNumeric else { return }
        let elapsed = CMClockGetTime(CMClockGetHostTimeClock()) - lastHost
        advanceIdle(to: lastSource + elapsed)
    }

    func advanceIdle(to time: CMTime) {
        guard accepting, lastSource.isNumeric, time.isNumeric else { return }
        guard let image else {
            if (time - lastSource).seconds >= historyDuration {
                lastHost = .invalid
                history.clear()
            }
            return
        }
        // A keyframe deadline alone does not mean the window has gone idle.
        // Let the next genuine frame carry that keyframe while motion continues.
        let gap = (time - lastEncoded).seconds
        guard gap >= 2 * interval.seconds else { return }
        if gap >= 0.24 || (time - lastKey).seconds >= 0.75 {
            encode(image, at: time)
        }
    }

    private func encode(_ buffer: CVPixelBuffer, at time: CMTime) {
        guard let encoder, !lastEncoded.isNumeric || time > lastEncoded else { return }
        lastEncoded = time
        let forceKey = !lastKey.isNumeric || (time - lastKey).seconds >= 0.75
        if forceKey { lastKey = time }
        let key = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        let status = VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer, presentationTimeStamp: time,
                                                     duration: interval, frameProperties: forceKey ? key : nil,
                                                     infoFlagsOut: nil) { [weak self] result, _, sample in
            guard let self else { return }
            if result != noErr {
                self.queue.async { self.abort(result) }
            } else if let sample {
                self.history.appendVideo(sample)
            }
        }
        if status != noErr { abort(status) }
    }

    private func abort(_ status: OSStatus) {
        guard encoder != nil else { return }
        shutdown()
        failed("The replay encoder stopped (\(status)). Try a smaller size or lower frame rate.")
    }

    func snapshot() async throws -> CaptureClip {
        try await withCheckedThrowingContinuation { reply in
            queue.async {
                reply.resume(with: Result {
                    guard let encoder = self.encoder,
                          VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid) == noErr,
                          let clip = try self.history.snapshot() else {
                        throw QError("No complete frames are available yet. Try again in a moment.")
                    }
                    return clip
                })
            }
        }
    }

    // Freeze first so an already requested save can finish from its snapshot.
    func freeze() { queue.async { self.stopInput() } }
    func close() async {
        await withCheckedContinuation { reply in
            queue.async {
                self.shutdown()
                reply.resume()
            }
        }
    }

    private func stopInput() {
        accepting = false
        timer?.cancel()
        timer = nil
        image = nil
    }

    private func shutdown() {
        stopInput()
        if let encoder { VTCompressionSessionInvalidate(encoder) }
        encoder = nil
        history.clear()
    }
}

// VideoToolbox can return frames from a different thread than the audio queue.
// A snapshot retains its own immutable references while encoding continues.
private final class CaptureHistory {
    private let lock = NSLock()
    private let seconds: Int
    private let interval: CMTime
    private let progress: (Int) -> Void
    private let byteLimit = 160 * 1024 * 1024
    private var video = [CMSampleBuffer]()
    private var audio = [[CMSampleBuffer](), [CMSampleBuffer]()]
    private var bytes = 0
    private var reported = 0

    init(seconds: Int, interval: CMTime, progress: @escaping (Int) -> Void) {
        self.seconds = seconds
        self.interval = interval
        self.progress = progress
    }

    private func size(_ sample: CMSampleBuffer) -> Int {
        sample.dataBuffer?.dataLength ?? sample.totalSampleSize
    }

    private func isKey(_ sample: CMSampleBuffer) -> Bool {
        (sample.sampleAttachments.first?[.notSync] as? Bool) != true
    }

    func appendVideo(_ sample: CMSampleBuffer) {
        lock.withLock {
            let time = sample.presentationTimeStamp
            guard time.isNumeric else { return }
            if let last = video.last, time <= last.presentationTimeStamp { return }
            let key = isKey(sample)
            guard !video.isEmpty || key else { return }
            video.append(sample)
            bytes += size(sample)
            if key || bytes > byteLimit { prune(at: time) }
            guard let first = video.first else { return }
            let span = time - first.presentationTimeStamp + interval
            let count = min(seconds, max(0, Int(span.seconds)))
            if count != reported {
                reported = count
                progress(count)
            }
        }
    }

    func appendAudio(_ sample: CMSampleBuffer, microphone: Bool) {
        lock.withLock {
            let track = microphone ? 1 : 0
            // Audio can arrive while VideoToolbox is still encoding the first frame.
            if let first = video.first, sample.presentationTimeStamp + sample.duration <= first.presentationTimeStamp {
                return
            }
            if let last = audio[track].last, sample.presentationTimeStamp <= last.presentationTimeStamp { return }
            audio[track].append(sample)
            bytes += size(sample)
            if bytes > byteLimit { prune(at: sample.presentationTimeStamp) }
        }
    }

    // Drop whole groups from RAM as the window advances. The exact privacy
    // boundary is applied separately when a snapshot is taken.
    private func prune(at time: CMTime) {
        let cutoff = time - CMTime(value: Int64(seconds), timescale: 1)
        var remove = 0
        for i in video.indices.dropFirst() {
            if video[i].presentationTimeStamp > cutoff && bytes <= byteLimit { break }
            if isKey(video[i]) {
                remove = i
                if bytes > byteLimit { break }
            }
        }
        if remove > 0 {
            for sample in video.prefix(remove) { bytes -= size(sample) }
            video.removeFirst(remove)
            let start = video[0].presentationTimeStamp
            for i in audio.indices {
                let expired = audio[i].prefix { $0.presentationTimeStamp + $0.duration <= start }
                for sample in expired { bytes -= size(sample) }
                audio[i].removeFirst(expired.count)
            }
        }
        if bytes > byteLimit {
            // Pathological frame sizes or missing keyframes must not cause unbounded growth.
            reset()
            progress(0)
        }
    }

    func snapshot() throws -> CaptureClip? {
        try lock.withLock {
            guard let last = video.last else { return nil }
            let end = last.presentationTimeStamp + interval
            let cutoff = end - CMTime(value: Int64(seconds), timescale: 1)
            // An MP4 edit list hides earlier samples during playback but leaves
            // their bytes in the file. Only pass in-range, decodable samples to the writer.
            guard let index = video.firstIndex(where: { $0.presentationTimeStamp >= cutoff && isKey($0) }) else {
                return nil
            }
            let start = video[index].presentationTimeStamp
            let sound = try audio.map { track in
                try track.compactMap { try CapturePCM.samples($0, from: start, until: end) }
            }
            return CaptureClip(video: Array(video[index...]), audio: sound[0], microphone: sound[1], start: start, end: end)
        }
    }

    private func reset() {
        video.removeAll()
        for i in audio.indices { audio[i].removeAll() }
        bytes = 0
        reported = 0
    }

    func clear() {
        lock.withLock {
            reset()
            progress(0)
        }
    }
}

// Audio blocks need not align with video frames. Copy just the PCM frames inside
// the clip at both boundaries, including for non-interleaved microphone data.
private enum CapturePCM {
    static func samples(_ sample: CMSampleBuffer, from start: CMTime, until end: CMTime) throws -> CMSampleBuffer? {
        let time = sample.presentationTimeStamp
        guard time < end, sample.numSamples > 0 else { return nil }
        if sample.duration.isNumeric {
            if time + sample.duration <= start { return nil }
            if time >= start && time + sample.duration <= end { return sample }
        }
        guard let description = sample.formatDescription,
              let rate = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mSampleRate,
              rate.isFinite, rate >= 1, rate <= Double(Int32.max) else {
            throw QError("The clip has an invalid audio sample rate.")
        }
        let scale = CMTimeScale(rate.rounded())
        let lower = max(0, Int(CMTimeConvertScale(start - time, timescale: scale, method: .roundTowardPositiveInfinity).value))
        let upper = min(sample.numSamples, Int(CMTimeConvertScale(end - time, timescale: scale, method: .roundTowardNegativeInfinity).value))
        guard lower < upper else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard upper - lower <= UInt32.max,
              let slice = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(upper - lower)) else {
            throw QError("Could not allocate the trimmed audio.")
        }
        slice.frameLength = slice.frameCapacity
        try sample.copyPCMData(fromRange: lower..<upper, into: slice.mutableAudioBufferList)
        return try buffer(slice, at: time + CMTime(value: Int64(lower), timescale: scale))
    }

    static func buffer(_ pcm: AVAudioPCMBuffer, at time: CMTime) throws -> CMSampleBuffer {
        let scale = CMTimeScale(pcm.format.sampleRate.rounded())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: scale),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: pcm.format.formatDescription, sampleCount: Int(pcm.frameLength),
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result)
        guard status == noErr, let result else { throw QError("Could not create the audio track.") }
        try result.setDataBuffer(fromAudioBufferList: pcm.audioBufferList)
        guard CMSampleBufferSetDataReady(result) == noErr else { throw QError("Could not finalize the audio track.") }
        return result
    }
}

struct CaptureClip {
    let video: [CMSampleBuffer]
    let audio: [CMSampleBuffer]
    let microphone: [CMSampleBuffer]
    let start: CMTime
    let end: CMTime

    // A microphone may be mono at another sample rate. Convert both sources
    // only during a mixed export and place them at their original timestamps.
    func soundtrack() throws -> [CMSampleBuffer] {
        guard !audio.isEmpty, !microphone.isEmpty else { return audio.isEmpty ? microphone : audio }
        let frames = Int(((end - start).seconds * 48_000).rounded())
        guard frames > 0, let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
              let mixed = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let output = mixed.floatChannelData else { throw QError("Could not allocate the clip audio mix.") }
        mixed.frameLength = mixed.frameCapacity
        for ch in 0..<2 { output[ch].initialize(repeating: 0, count: frames) }
        for track in [audio, microphone] {
            var converter: AVAudioConverter?
            for sample in track {
                try autoreleasepool {
                    guard let description = sample.formatDescription, sample.numSamples > 0 else { return }
                    let source = AVAudioFormat(cmAudioFormatDescription: description)
                    guard source.sampleRate.isFinite, source.sampleRate > 0, source.channelCount > 0 else {
                        throw QError("The clip includes an invalid audio format.")
                    }
                    if converter?.inputFormat != source {
                        converter = AVAudioConverter(from: source, to: format)
                        converter?.primeMethod = .none
                        if source.channelCount == 1 { converter?.channelMap = [0, 0] }
                    }
                    let capacity = ceil(Double(sample.numSamples) * format.sampleRate / source.sampleRate) + 32
                    guard capacity < Double(UInt32.max), sample.numSamples <= UInt32.max, let converter,
                          let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(sample.numSamples)),
                          let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
                        throw QError("The selected microphone format cannot be mixed with system audio.")
                    }
                    input.frameLength = input.frameCapacity
                    try sample.copyPCMData(fromRange: 0..<sample.numSamples, into: input.mutableAudioBufferList)
                    var used = false
                    var error: NSError?
                    let status = converter.convert(to: converted, error: &error) { _, flag in
                        if used { flag.pointee = .noDataNow; return nil }
                        used = true
                        flag.pointee = .haveData
                        return input
                    }
                    guard status != .error, let data = converted.floatChannelData else {
                        throw error ?? QError("Could not convert microphone or system audio.")
                    }
                    let offset = Int(((sample.presentationTimeStamp - start).seconds * format.sampleRate).rounded())
                    guard offset >= 0, offset < frames else { return }
                    let count = min(frames - offset, Int(converted.frameLength))
                    for ch in 0..<2 {
                        for i in 0..<count { output[ch][offset + i] += data[ch][i] * 0.5 }
                    }
                }
            }
        }
        return [try CapturePCM.buffer(mixed, at: start)]
    }

    func write(to url: URL) async throws {
        guard let first = video.first, first.presentationTimeStamp == start,
              first.sampleAttachments.first?[.notSync] as? Bool != true,
              [video, audio, microphone].allSatisfy({ track in
                  track.allSatisfy { $0.presentationTimeStamp >= start && $0.presentationTimeStamp < end }
              }) else { throw QError("Clip timing is invalid. No file was written.") }
        let scratch = url.deletingLastPathComponent().appendingPathComponent(".clip-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let export = try CaptureMovieWriter(url: scratch, clip: self)
        try await export.finish(start: start, end: end)
        try FileManager.default.moveItem(at: scratch, to: url)
    }
}

// Independently feed each track at the rate AVAssetWriter accepts. This keeps
// slow audio conversion or storage from blocking capture or the main actor.
private final class CaptureMovieWriter: @unchecked Sendable {
    private final class Track {
        let input: AVAssetWriterInput
        let next: () throws -> CMSampleBuffer?
        var finished = false

        init(_ input: AVAssetWriterInput, _ samples: [CMSampleBuffer]) {
            self.input = input
            var iterator = samples.makeIterator()
            next = { iterator.next() }
        }

        init(_ input: AVAssetWriterInput, output: AVAssetReaderTrackOutput, end: CMTime) {
            self.input = input
            // ScreenCaptureKit includes zero-sample timing markers in its files.
            // A one-packet lookahead keeps long recordings out of memory.
            func packet() -> CMSampleBuffer? {
                while let sample = output.copyNextSampleBuffer() {
                    if sample.numSamples > 0 && sample.presentationTimeStamp.isNumeric { return sample }
                }
                return nil
            }
            var pending: CMSampleBuffer?
            next = {
                guard let sample = pending ?? packet() else { return nil }
                pending = packet()
                guard pending == nil, input.mediaType == .video, sample.numSamples == 1,
                      sample.presentationTimeStamp + sample.duration < end else { return sample }
                var timing = try sample.sampleTimingInfo(at: 0)
                timing.duration = end - timing.presentationTimeStamp
                return try CMSampleBuffer(copying: sample, withNewTiming: [timing])
            }
        }
    }

    private let queue = DispatchQueue(label: "QUANT.replay.export", qos: .userInitiated)
    private let writer: AVAssetWriter
    private var reader: AVAssetReader?
    private var tracks = [Track]()
    private var pending: CheckedContinuation<Void, Error>?
    private var progress = ContinuousClock.now

    init(url: URL, recording: AVAsset, end: CMTime) async throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let source = try AVAssetReader(asset: recording)
        reader = source
        for track in try await recording.load(.tracks) where track.mediaType == .video || track.mediaType == .audio {
            guard let format = try await track.load(.formatDescriptions).first else {
                throw QError("Missing recording format.")
            }
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
            if track.mediaType == .video { input.transform = try await track.load(.preferredTransform) }
            guard source.canAdd(output), writer.canAdd(input) else { throw QError("Unsupported recording format.") }
            source.add(output)
            writer.add(input)
            tracks.append(Track(input, output: output, end: end))
        }
    }

    init(url: URL, clip: CaptureClip) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        guard let format = clip.video.first?.formatDescription else { throw QError("Missing video format.") }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        tracks.append(Track(video, clip.video))
        let sound = try clip.soundtrack()
        if let source = sound.first?.formatDescription,
           let description = CMAudioFormatDescriptionGetStreamBasicDescription(source) {
            let channels = min(2, max(1, Int(description.pointee.mChannelsPerFrame)))
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: channels, AVEncoderBitRateKey: channels * 96_000
            ]
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: source)
            tracks.append(Track(audio, sound))
        }
        for track in tracks {
            guard writer.canAdd(track.input) else { throw QError("The clip format is unsupported.") }
            writer.add(track.input)
        }
    }

    func finish(start: CMTime, end: CMTime) async throws {
        if let reader, !reader.startReading() { throw reader.error ?? QError("Could not read the recording.") }
        guard writer.startWriting() else { throw writer.error ?? QError("Could not start the MP4 export.") }
        // Match ScreenCaptureKit's owner-only files on volumes with POSIX permissions.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: writer.outputURL.path)
        writer.startSession(atSourceTime: start)
        try await withCheckedThrowingContinuation { reply in
            pending = reply
            for index in tracks.indices {
                tracks[index].input.requestMediaDataWhenReady(on: queue) { [weak self] in
                    guard let self else { return }
                    self.feed(self.tracks[index])
                }
            }
            watchProgress()
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? QError("Could not finish the MP4 file.") }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: writer.outputURL.path)
    }

    private func watchProgress() {
        queue.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let self, self.pending != nil else { return }
            if self.progress.duration(to: .now) >= .seconds(60) {
                self.fail(QError("MP4 export timed out. Check free space and the output folder."))
            } else {
                self.watchProgress()
            }
        }
    }

    private func feed(_ track: Track) {
        guard pending != nil, !track.finished else { return }
        do {
            while track.input.isReadyForMoreMediaData {
                guard let sample = try track.next() else {
                    track.finished = true
                    track.input.markAsFinished()
                    break
                }
                guard track.input.append(sample) else {
                    throw writer.error ?? QError("Could not write a media sample.")
                }
                progress = .now
            }
            if let error = reader?.error { throw error }
            guard writer.status == .writing else {
                throw writer.error ?? QError("MP4 export stopped. Check the output folder.")
            }
            if tracks.allSatisfy(\.finished) {
                let reply = pending
                pending = nil
                reply?.resume()
            }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        guard let reply = pending else { return }
        pending = nil
        reader?.cancelReading()
        writer.cancelWriting()
        reply.resume(throwing: error)
    }
}
