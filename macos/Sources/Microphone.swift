import AVFoundation
import AudioToolbox
import CoreAudio
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

struct MicTuning: Equatable, Sendable {
    var gain: Float = 0
    var lowCut = false
    var level = false
    var gate = false
    var pitch: Float = 0
    var brightness: Float = 0
    var echo: Float = 0
    var listen = false
    var volume: Float = 25
}

private enum MicWAV {
    static func format(channels: AVAudioChannelCount) throws -> AVAudioFormat {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels)
        else { throw QError("Could not configure 48 kHz audio.") }
        return format
    }

    static func create(at url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw QError("The destination already exists. Choose another file name.")
        }
        return try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
    }

    static func checkLength(_ frames: Int64, channels: AVAudioChannelCount) throws {
        guard frames > 0 else { throw QError("No audio to save.") }
        guard frames < (Int64(UInt32.max) - 65_536) / (2 * Int64(channels)) else {
            throw QError("This recording reaches the 4 GB WAV limit. Use a shorter take.")
        }
    }
}

/// The recording callback precedes the final mixer, so headphone level and mute
/// never affect the WAV. Live input requires a fixed-rate pitch effect.
final class MicChain {
    private let output = AVAudioMixerNode()
    private let input = AVAudioMixerNode()
    private let equalizer = AVAudioUnitEQ(numberOfBands: 2)
    private let dynamics = MicChain.unit(kAudioUnitSubType_DynamicsProcessor)
    private let limiter = MicChain.unit(kAudioUnitSubType_PeakLimiter)
    private let filePitch: AVAudioUnitTimePitch?
    private let livePitch: AVAudioUnitEffect?
    private let echo: AVAudioUnitDelay?
    private let interactive: Bool
    private var capture: MicCaptureBuffer?
    static let echoDuration: TimeInterval = 0.18
    // The delay's interpolation and low-pass filter continue a few frames beyond
    // the nominal echo time. Retain the last repeat even on an abrupt file ending.
    static let echoTailFrames: Int64 = Int64((echoDuration * 48_000).rounded()) + 16

    private static func unit(_ subtype: OSType) -> AVAudioUnitEffect {
        AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: subtype,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    }

    init(engine: AVAudioEngine, source: AVAudioNode, sourceFormat: AVAudioFormat,
         format: AVAudioFormat, voice: Bool, tuning: MicTuning, interactive: Bool = false) throws {
        self.interactive = interactive
        // AVAudioUnitTimePitch is a format converter. Connecting one anywhere
        // downstream of a microphone aborts AVAudioEngine.start, even in bypass.
        // AUPitch is a real-time effect with equal input and output frame counts.
        filePitch = voice && !interactive ? AVAudioUnitTimePitch() : nil
        livePitch = voice && interactive ? MicChain.unit(kAudioUnitSubType_Pitch) : nil
        echo = voice ? AVAudioUnitDelay() : nil
        var nodes: [AVAudioNode] = [input, equalizer, dynamics]
        if let livePitch { nodes.append(livePitch) }
        if let filePitch { nodes.append(filePitch) }
        if let echo { nodes.append(echo) }
        nodes += [limiter, output]
        for node in nodes { engine.attach(node) }
        engine.connect(source, to: input, format: sourceFormat)
        for (a, b) in zip(nodes, nodes.dropFirst() + [engine.mainMixerNode]) {
            engine.connect(a, to: b, format: format)
        }

        // Keep AUPitch active at zero semitones. Toggling bypass on a running
        // input switches delay lines and creates a click in the recorded WAV.
        livePitch?.bypass = false
        // AUPitch exposes Analysis Size through its parameter tree. Shorten the
        // default 60 ms window for monitoring, but keep the component default
        // if its parameter layout changes on another macOS release.
        if let analysis = livePitch?.auAudioUnit.parameterTree?.parameter(withAddress: 5),
           analysis.unit == .milliseconds, analysis.minValue == 20, analysis.maxValue == 120 {
            analysis.value = 30
        }

        equalizer.bands[0].filterType = .highPass
        equalizer.bands[0].frequency = 80
        equalizer.bands[1].filterType = .highShelf
        equalizer.bands[1].frequency = 2_500
        echo?.delayTime = Self.echoDuration
        echo?.feedback = 0
        try apply(tuning)
    }

    func apply(_ tuning: MicTuning) throws {
        equalizer.globalGain = tuning.gain
        equalizer.bands[0].bypass = !tuning.lowCut
        equalizer.bands[1].gain = tuning.brightness
        // Keep a unity shelf and the dynamics processor in the live signal path.
        // Bypassing them at 0 dB causes clicks and a 256-frame timing jump while
        // the gain slider crosses zero. Offline jobs never change gain mid-stream.
        equalizer.bands[1].bypass = !interactive && tuning.brightness == 0
        // A sustained overdriven signal can cause the peak limiter to suppress entire
        // passages. Keep the loudest boosted input just below full scale before limiting.
        let boost = tuning.gain > 0 || tuning.brightness > 0
        dynamics.bypass = !interactive && !tuning.level && !tuning.gate && !boost
        if !dynamics.bypass {
            func set(_ id: AudioUnitParameterID, _ value: Float) throws {
                guard AudioUnitSetParameter(dynamics.audioUnit, id, kAudioUnitScope_Global, 0, value, 0) == noErr
                else { throw QError("The audio processor could not apply the requested settings.") }
            }
            try set(kDynamicsProcessorParam_Threshold, tuning.level ? -16 : (boost ? -2 : 20))
            try set(kDynamicsProcessorParam_HeadRoom, tuning.level ? 8 : 1)
            try set(kDynamicsProcessorParam_ExpansionRatio, tuning.gate ? 3 : 1)
            try set(kDynamicsProcessorParam_ExpansionThreshold, -48)
            try set(kDynamicsProcessorParam_OverallGain, tuning.level ? 4 : 0)
        }
        if let livePitch {
            guard AudioUnitSetParameter(livePitch.audioUnit, kTimePitchParam_Pitch, kAudioUnitScope_Global,
                                        0, tuning.pitch * 100, 0) == noErr else {
                throw QError("Could not change the live voice pitch.")
            }
        }
        filePitch?.pitch = tuning.pitch * 100
        filePitch?.bypass = tuning.pitch == 0
        echo?.wetDryMix = tuning.echo
        echo?.bypass = tuning.echo == 0
    }

    var latency: TimeInterval {
        var time = limiter.latency
        if !dynamics.bypass { time += dynamics.latency }
        if let filePitch, !filePitch.bypass { time += filePitch.latency }
        if let livePitch { time += livePitch.latency }
        return time
    }

    func observe(_ take: MicTake) throws {
        guard capture == nil else { throw QError("The input is already being monitored.") }
        let buffer = try MicCaptureBuffer(take: take)
        let context = Unmanaged.passUnretained(buffer).toOpaque()
        guard AudioUnitAddRenderNotify(limiter.audioUnit, micPostRender, context) == noErr else {
            throw QError("Could not start the audio meter.")
        }
        capture = buffer
    }

    func drain() -> MicReading? { capture?.drain() }

    /// The caller stops the engine first. No render callback can then race the last write.
    @discardableResult func stopObserving() -> MicReading? {
        guard let buffer = capture else { return nil }
        AudioUnitRemoveRenderNotify(limiter.audioUnit, micPostRender, Unmanaged.passUnretained(buffer).toOpaque())
        capture = nil
        return buffer.drain()
    }

    deinit { stopObserving() }
}

enum MicModelPreview: Int, CaseIterable, Sendable {
    case quick = 5, medium = 10, full = 20
}

/// Manual rendering is configured before the engine's I/O nodes are accessed.
/// A file preview never opens an input device or requests recording permission.
actor MicRenderer {
    func render(input: URL, output: URL, tuning: MicTuning, preview: Bool, model: MicAI? = nil,
                modelPreview: MicModelPreview = .quick,
                progress: @Sendable (Double) -> Void = { _ in }) throws {
        try Task.checkCancellation()
        let file = try AVAudioFile(forReading: input)
        let source = file.processingFormat
        guard file.length > 0, (1...2).contains(source.channelCount),
              (8_000...192_000).contains(source.sampleRate) else {
            throw QError("Choose a non-empty mono or stereo file between 8 and 192 kHz.")
        }
        let format = try MicWAV.format(channels: source.channelCount)
        let outputFormat = try MicWAV.format(channels: model == nil ? source.channelCount : 1)
        let duration = Double(file.length) / source.sampleRate
        let tail = model == nil && tuning.echo > 0 ? MicChain.echoTailFrames : 0
        let previewLimit = model == nil ? 20 : Double(modelPreview.rawValue)
        let seconds = preview ? min(previewLimit, duration) : duration
        guard seconds * format.sampleRate <= Double(UInt32.max) else {
            throw QError("This file exceeds the 4 GB WAV limit. Use a shorter file.")
        }
        let length = Int64((seconds * format.sampleRate).rounded()) + tail
        try MicWAV.checkLength(length, channels: outputFormat.channelCount)
        let engine = AVAudioEngine()
        let block: AVAudioFrameCount = model == nil ? 4096 : MicAI.frames
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: block)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let chain: MicChain?
        var converted: AVAudioPCMBuffer?
        if model != nil {
            // The model receives just the resampled input, independently of the DSP settings.
            chain = nil
            engine.connect(player, to: engine.mainMixerNode, format: source)
            converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: MicAI.frames * 2)
            guard converted != nil else { throw QError("Could not allocate a model output buffer.") }
        } else {
            chain = try MicChain(engine: engine, source: player, sourceFormat: source,
                                 format: format, voice: true, tuning: tuning)
        }
        if preview && duration > previewLimit {
            player.scheduleSegment(file, startingFrame: 0, frameCount: AVAudioFrameCount(previewLimit * source.sampleRate), at: nil)
        } else {
            player.scheduleFile(file, at: nil)
        }
        try engine.start()
        player.play()
        defer { player.stop(); engine.stop() }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else {
            throw QError("Could not allocate an audio buffer.")
        }
        let destination = try MicWAV.create(at: output, format: outputFormat)
        var complete = false
        defer {
            destination.close()
            if !complete { try? FileManager.default.removeItem(at: output) }
        }

        // Flush the processors' startup delay before writing, preserving the end of the take.
        var warmup = Int64(((chain?.latency ?? 0) * format.sampleRate).rounded())
        var written: Int64 = 0
        var modelFrames: Int64 = 0
        var sequence: UInt64 = 0
        var retries = 0
        var lastPercent = -1
        while written < length {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(Int64(block), warmup > 0 ? warmup : length - written))
            let status = try engine.renderOffline(count, to: buffer)
            if status == .cannotDoInCurrentContext && retries < 8 {
                retries += 1
                continue
            }
            guard status == .success, buffer.frameLength > 0 else {
                throw QError("Could not render the audio. Try a WAV, AIFF or M4A file.")
            }
            retries = 0
            if warmup > 0 {
                warmup -= Int64(buffer.frameLength)
                continue
            }
            if let model, let converted {
                sequence += 1
                try model.process(buffer, into: converted, sequence: sequence)
                modelFrames += Int64(converted.frameLength)
                try MicWAV.checkLength(modelFrames, channels: 1)
                try destination.write(from: converted)
            } else {
                try destination.write(from: buffer)
            }
            written += Int64(buffer.frameLength)
            let percent = Int(100 * written / length)
            if percent != lastPercent {
                lastPercent = percent
                progress(Double(written) / Double(length))
            }
        }
        try Task.checkCancellation()
        complete = true
    }
}

struct MicReading: Sendable {
    var peakDB: Double = -80
    var seconds: Double = 0
    var error: String?
}

/// The live engine drains audio to disk on its own actor, away from the render thread.
final class MicTake: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var frames: Int64 = 0
    private var paused = false
    private var failure: String?

    func begin(at url: URL) throws {
        try lock.withLock {
            guard file == nil else { throw QError("A recording is already in progress.") }
            file = try MicWAV.create(at: url, format: MicWAV.format(channels: 1))
            frames = 0
            paused = false
            failure = nil
        }
    }

    func setPaused(_ value: Bool) { lock.withLock { paused = value } }

    func consume(_ buffer: AVAudioPCMBuffer) -> MicReading {
        var peak: Float = 0
        if let samples = buffer.floatChannelData {
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[0][i])) }
        }
        return lock.withLock {
            if let file, !paused, failure == nil, buffer.frameLength > 0 {
                do {
                    guard buffer.format.sampleRate == file.processingFormat.sampleRate,
                          buffer.format.channelCount == file.processingFormat.channelCount,
                          buffer.format.commonFormat == file.processingFormat.commonFormat,
                          buffer.format.isInterleaved == file.processingFormat.isInterleaved else {
                        throw QError("The audio format changed. Check the input and restart the recording.")
                    }
                    let end = frames + Int64(buffer.frameLength)
                    try MicWAV.checkLength(end, channels: 1)
                    try file.write(from: buffer)
                    frames = end
                } catch {
                    failure = error.localizedDescription
                }
            }
            return MicReading(peakDB: 20 * log10(max(0.0001, Double(peak))),
                              seconds: Double(frames) / 48_000, error: failure)
        }
    }

    func finish() throws -> (url: URL?, error: String?) {
        try lock.withLock {
            guard let file else { return (nil, nil) }
            let url = file.url
            file.close()
            self.file = nil
            guard frames > 0 else {
                try? FileManager.default.removeItem(at: url)
                throw QError(failure ?? "No samples were recorded. Check the input and try a longer take.")
            }
            // A pause may already have drained the failing block. Return the
            // error with the partial recording even if no more blocks arrive.
            return (url, failure)
        }
    }
}

// An AVAudioEngine tap delivers complete buffers of at least 100 ms and loses the
// last partial buffer on stop. Take every post-render block instead. Only the audio
// thread advances the producer position. Only MicLiveEngine advances the reader.
private let micPostRender: AURenderCallback = { context, flags, _, _, frames, list in
    if flags.pointee.contains(.unitRenderAction_PostRender) {
        let buffer = Unmanaged<MicCaptureBuffer>.fromOpaque(context).takeUnretainedValue()
        buffer.append(list, frames: Int(frames), silent: flags.pointee.contains(.unitRenderAction_OutputIsSilence))
    }
    return noErr
}

private final class MicCaptureBuffer {
    private static let capacity = 131_072
    private let samples: UnsafeMutablePointer<Float>
    private let producer = Atomic<Int>(0)
    private let reader = Atomic<Int>(0)
    private let failed = Atomic<Bool>(false)
    private let block: AVAudioPCMBuffer
    private let take: MicTake

    init(take: MicTake) throws {
        let format = try MicWAV.format(channels: 1)
        guard let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw QError("Could not allocate a recording buffer.")
        }
        self.block = block
        self.take = take
        samples = .allocate(capacity: Self.capacity)
        samples.initialize(repeating: 0, count: Self.capacity)
    }

    deinit { samples.deallocate() }

    // Real-time path. No file I/O, allocation, locks, UI calls or task scheduling.
    func append(_ list: UnsafeMutablePointer<AudioBufferList>?, frames: Int, silent: Bool) {
        guard frames > 0, !failed.load(ordering: .relaxed) else { return }
        let start = producer.load(ordering: .relaxed)
        let available = Self.capacity - (start - reader.load(ordering: .acquiring))
        guard frames <= available else { failed.store(true, ordering: .releasing); return }
        let offset = start % Self.capacity
        let first = min(frames, Self.capacity - offset)
        if silent {
            samples.advanced(by: offset).update(repeating: 0, count: first)
            if first < frames { samples.update(repeating: 0, count: frames - first) }
        } else {
            guard let list, list.pointee.mNumberBuffers == 1, list.pointee.mBuffers.mNumberChannels == 1,
                  Int(list.pointee.mBuffers.mDataByteSize) >= frames * MemoryLayout<Float>.size,
                  let source = list.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                failed.store(true, ordering: .releasing)
                return
            }
            samples.advanced(by: offset).update(from: source, count: first)
            if first < frames { samples.update(from: source.advanced(by: first), count: frames - first) }
        }
        producer.store(start + frames, ordering: .releasing)
    }

    func drain() -> MicReading? {
        let end = producer.load(ordering: .acquiring)
        var index = reader.load(ordering: .relaxed)
        var reading: MicReading?
        while index < end {
            let offset = index % Self.capacity
            let count = min(Int(block.frameCapacity), Self.capacity - offset, end - index)
            block.frameLength = AVAudioFrameCount(count)
            block.floatChannelData![0].update(from: samples.advanced(by: offset), count: count)
            index += count
            reader.store(index, ordering: .releasing)
            var next = take.consume(block)
            next.peakDB = max(reading?.peakDB ?? -80, next.peakDB)
            reading = next
        }
        if failed.load(ordering: .acquiring) {
            return MicReading(error: "The input format changed or the recording buffer filled. Check the device and available disk space.")
        }
        return reading
    }
}

struct MicInput: Identifiable, Sendable {
    let id: AudioDeviceID
    let name: String
}

actor MicLiveEngine {
    private var engine: AVAudioEngine?
    private var chain: MicChain?
    private var observer: NSObjectProtocol?
    private var take: MicTake?
    private var polling: Task<Void, Never>?

    func devices() -> [MicInput] {
        let devices = (try? AudioHardwareSystem.shared.devices) ?? []
        return devices.compactMap { device in
            guard let name = try? device.name,
                  (try? device.streams.contains(where: { try $0.direction == .input })) == true
            else { return nil }
            return MicInput(id: device.id, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func start(device: AudioDeviceID, voice: Bool, tuning: MicTuning, record: String?,
               update: @escaping @Sendable (MicReading) -> Void) throws {
        try Task.checkCancellation()
        guard engine == nil else { throw QError("The microphone is already active.") }
        let newEngine = AVAudioEngine()
        let input = newEngine.inputNode
        if device != 0 { try input.auAudioUnit.setDeviceID(device) }
        let hardware = input.inputFormat(forBus: 0)
        let source = input.outputFormat(forBus: 0)
        let output = newEngine.outputNode.outputFormat(forBus: 0)
        guard hardware.channelCount > 0, hardware.sampleRate > 0,
              source.channelCount > 0, source.sampleRate > 0,
              output.channelCount > 0, output.sampleRate > 0 else {
            throw QError("Choose a working input and output in System Settings → Sound.")
        }
        let destination = try record.map { try Q.uniqueOutput($0, ext: "wav") }
        try start(engine: newEngine, source: input, format: source, voice: voice, tuning: tuning,
                  destination: destination, update: update)
    }

    // Keep hardware discovery separate from the audio graph and recording lifecycle.
    // Tests feed a player node on an offline engine without constructing an input node.
    func start(engine newEngine: AVAudioEngine, source: AVAudioNode, format sourceFormat: AVAudioFormat,
               voice: Bool, tuning: MicTuning, destination: URL?,
               update: @escaping @Sendable (MicReading) -> Void) throws {
        try Task.checkCancellation()
        guard engine == nil else { throw QError("The microphone is already active.") }
        let format = try MicWAV.format(channels: 1)
        let newChain = try MicChain(engine: newEngine, source: source, sourceFormat: sourceFormat,
                                    format: format, voice: voice, tuning: tuning, interactive: true)
        newEngine.mainMixerNode.outputVolume = tuning.listen ? tuning.volume / 100 : 0
        let freshTake = MicTake()
        if let destination { try freshTake.begin(at: destination) }
        do {
            try newChain.observe(freshTake)
            try Task.checkCancellation()
            // AVFAudio may raise an Objective-C exception instead of returning
            // an NSError while validating a hardware input graph.
            try MicEngineGuard.start(newEngine)
        } catch {
            newEngine.stop()
            newChain.stopObserving()
            _ = try? freshTake.finish()
            throw error
        }
        take = freshTake
        engine = newEngine
        chain = newChain
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                if let reading = await self.poll() { update(reading) }
            }
        }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                           object: newEngine, queue: nil) { _ in
            update(MicReading(error: "The audio device changed. Check your headphones and restart the input."))
        }
    }

    private func poll() -> MicReading? { Task.isCancelled ? nil : chain?.drain() }

    func apply(_ tuning: MicTuning) throws {
        engine?.mainMixerNode.outputVolume = tuning.listen ? tuning.volume / 100 : 0
        try chain?.apply(tuning)
    }

    func beginTake(stem: String) throws {
        try beginTake(at: Q.uniqueOutput(stem, ext: "wav"))
    }

    func beginTake(at url: URL) throws {
        try Task.checkCancellation()
        guard let take, engine?.isRunning == true else {
            throw QError("The input stopped. Restart it before recording.")
        }
        // Discard the metering-only audio that predates the Record action.
        if let issue = chain?.drain()?.error { throw QError(issue) }
        try take.begin(at: url)
    }

    @discardableResult func pause(_ value: Bool) -> String? {
        // Flush the old state before changing it, including samples captured while paused.
        let error = chain?.drain()?.error
        take?.setPaused(value)
        return error
    }

    func stop() throws -> (url: URL?, error: String?) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        polling?.cancel()
        polling = nil
        engine?.stop()
        let last = chain?.stopObserving()
        engine = nil
        chain = nil
        defer { take = nil }
        let saved = try take?.finish()
        return (saved?.url, saved?.error ?? last?.error)
    }
}

private enum MicActivity {
    case idle, starting, metering, recording, paused, stopping, rendering, playing, exporting
    var live: Bool { self == .metering || self == .recording || self == .paused }
    var capturing: Bool { self == .recording || self == .paused }
    var fileBusy: Bool { self == .rendering || self == .playing || self == .exporting }
}

@MainActor
private final class MicController: ObservableObject {
    // Keep sessions in the quit gate while a view is disappearing and its WAV is still closing.
    private static var active: [ObjectIdentifier: MicController] = [:]
    static func prepareForQuit() async {
        let controllers = Array(active.values)
        for controller in controllers { controller.stop() }
        for controller in controllers { await controller.job?.value }
    }

    let id: String
    @Published var tuning: MicTuning
    @Published var devices: [MicInput] = []
    @Published var device: AudioDeviceID = 0
    @Published var useFile = false
    @Published var useModel = false
    @Published var modelPort = "18888"
    @Published var modelPreview: MicModelPreview = .quick
    var modelFile: Bool { id == "voice" && useFile && useModel }
    @Published var source: URL?
    @Published var result: URL?
    @Published var error: String?
    @Published var reading = MicReading()
    @Published var activity: MicActivity = .idle {
        didSet {
            if activity == .idle { Self.active.removeValue(forKey: ObjectIdentifier(self)) }
            else if oldValue == .idle { Self.active[ObjectIdentifier(self)] = self }
        }
    }
    @Published var progress = 0.0
    private let live = MicLiveEngine()
    private let renderer = MicRenderer()
    private var job: Task<Void, Never>?
    private var session = UUID()

    init(id: String) {
        self.id = id
        tuning = MicTuning(lowCut: id == "narration", level: id == "narration")
    }

    var stem: String {
        switch id {
        case "voice": return "Voice"
        case "narration": return "Narration"
        default: return "Microphone"
        }
    }

    func refresh() async {
        let inputs = await live.devices()
        guard activity == .idle else { return }
        if !inputs.contains(where: { $0.id == device }) { device = 0 }
        devices = inputs
    }

    func start(record: Bool) {
        let running = activity == .metering
        guard activity == .idle || (running && record) else { return }
        error = nil
        if !running {
            session = UUID()
            reading = MicReading()
        }
        let token = session
        activity = .starting
        job = Task { [self] in
            do {
                try Task.checkCancellation()
                if running {
                    try await live.beginTake(stem: stem)
                } else {
                    let allowed: Bool
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized: allowed = true
                    case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    default: allowed = false
                    }
                    try Task.checkCancellation()
                    guard allowed else {
                        throw QError("Allow QUANT to use the microphone in System Settings → Privacy & Security → Microphone.")
                    }
                    try await live.start(device: device, voice: id == "voice", tuning: tuning,
                                         record: record ? stem : nil) { [weak self] reading in
                        Task { @MainActor in
                            guard let self, self.session == token else { return }
                            if let failure = reading.error { self.stop(reason: failure) }
                            else { self.reading = reading }
                        }
                    }
                }
                try Task.checkCancellation()
                if record { result = nil }
                activity = record ? .recording : .metering
            } catch {
                guard session == token else { return }
                self.error = error.localizedDescription
                activity = running ? .metering : .idle
            }
        }
    }

    func setPaused(_ value: Bool) {
        guard activity.capturing else { return }
        activity = value ? .paused : .recording
        let token = session
        Task {
            if let error = await live.pause(value), session == token { stop(reason: error) }
        }
    }

    func apply() {
        guard activity.live else { return }
        let token = session
        Task {
            do { try await live.apply(tuning) }
            catch { if token == session { stop(reason: error.localizedDescription) } }
        }
    }

    func stop(reason: String? = nil) {
        guard activity != .idle && activity != .stopping else { return }
        job?.cancel()
        if activity.fileBusy { return }
        session = UUID()
        activity = .stopping
        tuning.listen = false
        error = reason
        job = Task {
            do {
                let saved = try await live.stop()
                if let file = saved.url { result = file }
                if let issue = saved.error ?? reason {
                    error = saved.url == nil ? issue : "Partial recording saved. \(issue)"
                }
            } catch { self.error = reason ?? error.localizedDescription }
            reading = MicReading()
            activity = .idle
        }
    }

    func render(preview: Bool) {
        guard id == "voice", useFile, let source, activity == .idle else { return }
        error = nil
        if !preview { result = nil }
        progress = 0
        session = UUID()
        let token = session
        activity = preview ? .rendering : .exporting
        let settings = tuning
        let port = modelFile ? modelPort : nil
        let length = modelPreview
        job = Task { [self] in
            defer { activity = .idle }
            do {
                try Task.checkCancellation()
                let model = try port.map { try MicAI(port: $0) }
                let suffix = model == nil ? "-voice" : "-w-okada"
                let output = try preview
                    ? FileManager.default.temporaryDirectory.appendingPathComponent("quant-\(UUID().uuidString).wav")
                    : Q.uniqueOutput(source.deletingPathExtension().lastPathComponent + suffix, ext: "wav")
                defer { if preview { try? FileManager.default.removeItem(at: output) } }
                try await renderer.render(input: source, output: output, tuning: settings,
                                          preview: preview, model: model, modelPreview: length) { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.session == token,
                              self.activity == .rendering || self.activity == .exporting else { return }
                        self.progress = value
                    }
                }
                if preview {
                    try Task.checkCancellation()
                    let player = try AVAudioPlayer(contentsOf: output)
                    guard player.play() else { throw QError("Could not start playback. Check your sound output.") }
                    defer { player.stop() }
                    progress = 0
                    activity = .playing
                    while player.isPlaying {
                        try await Task.sleep(for: .milliseconds(100))
                        progress = player.currentTime / max(0.01, player.duration)
                    }
                } else {
                    result = output
                }
            } catch is CancellationError {
                return
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct MicPanel: View {
    let id: String
    @StateObject private var studio: MicController

    init(id: String) {
        self.id = id
        _studio = StateObject(wrappedValue: MicController(id: id))
    }

    @MainActor static func prepareForQuit() async {
        await MicController.prepareForQuit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if id == "voice" {
                Picker("Source", selection: $studio.useFile) {
                    Text("Microphone").tag(false)
                    Text("Audio file").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(studio.activity != .idle)
                .onChange(of: studio.useFile) { _, _ in
                    studio.useModel = false
                    studio.error = nil
                    studio.result = nil
                }
            }

            if studio.useFile { fileControls } else { microphoneControls }

            if !studio.modelFile { effects }

            if let error = studio.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let result = studio.result { ResultFile(url: result) }
            if id == "voice" && !studio.modelFile {
                Text("Pitch is in semitones. Effects apply to QUANT playback and saved files only.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .task { await studio.refresh() }
        .onChange(of: studio.tuning) { _, _ in studio.apply() }
        .onDisappear { studio.stop() }
    }

    private var effects: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(id == "voice" ? "Voice effects" : "Signal processing").font(.headline)
                    Spacer()
                    Button("Reset") {
                        studio.tuning = MicTuning(lowCut: id == "narration", level: id == "narration",
                                                  listen: studio.tuning.listen, volume: studio.tuning.volume)
                    }
                    .controlSize(.small)
                }
                if id == "voice" {
                    HStack(spacing: 8) {
                        preset("Natural", 0, 0, 0)
                        preset("Deep", -5, -4, 0)
                        preset("Bright", 4, 5, 0)
                        preset("Tiny", 9, 3, 5)
                        preset("Cave", -3, -3, 32)
                    }
                    .controlSize(.small)
                }
                parameter(id == "microphone" ? "QUANT gain" : "Gain", $studio.tuning.gain, -20...24, "dB")
                    .help("Adjust the sound level for QUANT playback and recordings.")
                if id == "voice" {
                    parameter("Pitch", $studio.tuning.pitch, -12...12, "st")
                    parameter("Brightness", $studio.tuning.brightness, -12...12, "dB")
                    parameter("Echo", $studio.tuning.echo, 0...45, "%")
                }
                Divider()
                HStack(spacing: 20) {
                    Toggle("Low cut · 80 Hz", isOn: $studio.tuning.lowCut)
                        .help("Reduce low-frequency rumble.")
                    Toggle("Level voice", isOn: $studio.tuning.level)
                        .help("Compress loud peaks and lift quieter speech.")
                    Toggle("Noise gate", isOn: $studio.tuning.gate)
                        .help("Attenuate quiet sounds below −48 dBFS.")
                }
            }
            .padding(8)
        }
        .disabled(studio.activity != .idle && !studio.activity.live)
    }

    private var microphoneControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("Input", selection: $studio.device) {
                        Text("System default").tag(AudioDeviceID(0))
                        ForEach(studio.devices) { device in Text(device.name).tag(device.id) }
                    }
                    Button { Task { await studio.refresh() } } label: {
                        Label("Refresh inputs", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }.help("Refresh inputs")
                }
                .disabled(studio.activity != .idle)
                meter
                HStack {
                    Toggle("Monitor (use headphones)", isOn: $studio.tuning.listen)
                    Spacer(minLength: 10)
                    QStepSlider("Monitor volume", value: $studio.tuning.volume, in: 0...100, unit: "%")
                        .frame(maxWidth: 160, minHeight: 22)
                        .disabled(!studio.tuning.listen)
                    Text("\(Int(studio.tuning.volume))%")
                        .monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                }
                .disabled(studio.activity == .starting || studio.activity == .stopping)
                HStack(spacing: 10) {
                    if studio.activity.capturing {
                        let paused = studio.activity == .paused
                        Button("Stop & save", systemImage: "stop.fill") { studio.stop() }
                            .buttonStyle(.borderedProminent)
                        Button(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill") {
                            studio.setPaused(!paused)
                        }
                        Spacer()
                        Label(paused ? "Paused" : "Recording", systemImage: paused ? "pause.circle" : "record.circle")
                            .foregroundStyle(paused ? Color.secondary : Color.red)
                        Text(elapsed).monospacedDigit().font(.headline)
                    } else if studio.activity == .starting || studio.activity == .stopping {
                        ProgressView().controlSize(.small)
                        Text(studio.activity == .starting ? "Starting input…" : "Stopping input…")
                    } else {
                        if studio.activity == .metering {
                            recordButton.buttonStyle(.borderedProminent)
                            Button("Stop input", systemImage: "stop.fill") { studio.stop() }
                            Spacer()
                            Label(studio.tuning.listen ? "Monitoring" : "Measuring", systemImage: "waveform")
                                .foregroundStyle(.secondary)
                        } else if id == "narration" {
                            recordButton.buttonStyle(.borderedProminent)
                            testButton
                        } else {
                            testButton.buttonStyle(.borderedProminent)
                            recordButton
                        }
                    }
                }
                Text(inputHint)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }

    private var inputHint: String {
        if studio.activity == .paused {
            return studio.tuning.listen
                ? "Recording is paused. The microphone and audio monitoring are still on."
                : "Recording is paused. The microphone and level meter are still on."
        }
        return studio.tuning.listen
            ? "Monitoring uses your Mac’s current output. Use headphones to avoid feedback. Recordings save when you stop or leave."
            : "Aim for −12 to −6 dBFS. Recordings save as 48 kHz mono WAV when you stop or leave."
    }

    private var recordButton: some View {
        Button("Record WAV", systemImage: "record.circle") { studio.start(record: true) }
    }

    private var testButton: some View {
        Button(studio.tuning.listen ? "Start monitoring" : "Test input", systemImage: "waveform") {
            studio.start(record: false)
        }
    }

    private var meter: some View {
        let peak = studio.reading.peakDB
        let level = max(0, min(1, (peak + 60) / 60))
        let number = peak <= -80 ? "−∞ dBFS" : String(format: "%.1f dBFS", peak)
        return HStack {
            Text("Peak").foregroundStyle(.secondary)
            ProgressView(value: level)
                .tint(peak > -1 ? Color.red : (peak > -6 ? Color.orange : Color.accentColor))
                .accessibilityLabel("Audio peak").accessibilityValue(number)
            Text(number).monospacedDigit().frame(width: 84, alignment: .trailing)
        }
    }

    private var elapsed: String {
        let seconds = Int(studio.reading.seconds)
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private var fileControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Button("Choose audio…", systemImage: "folder") {
                        Q.pickFile([.audio]) { file in
                            studio.source = file
                            studio.useModel = false
                            studio.error = nil
                            studio.result = nil
                        }
                    }
                    .disabled(studio.activity != .idle)
                    Text(studio.source?.lastPathComponent ?? "Choose a mono or stereo file.")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Toggle("Use my local w-okada AI server for this file", isOn: $studio.useModel)
                    .disabled(studio.source == nil || studio.activity != .idle)
                    .onChange(of: studio.useModel) { _, _ in
                        studio.error = nil
                        studio.result = nil
                    }
                if studio.modelFile { modelOptions }
                if studio.activity.fileBusy {
                    HStack {
                        let playing = studio.activity == .playing
                        Text(playing ? "Playing" : (studio.activity == .exporting ? "Exporting…" : "Preparing…"))
                        ProgressView(value: studio.progress)
                        Button(playing ? "Stop preview" : "Cancel") { studio.stop() }
                    }
                } else {
                    HStack {
                        Button(studio.modelFile ? "Export WAV via w-okada" : "Export WAV",
                               systemImage: "square.and.arrow.down") {
                            studio.render(preview: false)
                        }
                        .buttonStyle(.borderedProminent)
                        Button(studio.modelFile ? "Preview via w-okada · \(studio.modelPreview.rawValue) s" : "Preview first 20 s",
                               systemImage: "play.fill") {
                            studio.render(preview: true)
                        }
                    }
                    .disabled(studio.source == nil || (studio.modelFile && MicAI.parsePort(studio.modelPort) == nil))
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var modelOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Start a trusted w-okada server on this Mac with an original synthetic voice. Set input and output to 48 kHz mono. The server and model are separate from QUANT.")
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Text("127.0.0.1").monospaced()
                Text("Port")
                TextField("Port", text: $studio.modelPort)
                    .frame(width: 108)
                    .disabled(studio.activity != .idle)
                Text("POST /test · PCM16").monospaced().foregroundStyle(.secondary)
            }
            if MicAI.parsePort(studio.modelPort) == nil {
                Text("Enter a port from 1 to 65535.").foregroundStyle(.orange)
            }
            Picker("Preview length", selection: $studio.modelPreview) {
                ForEach(MicModelPreview.allCases, id: \.self) { Text("\($0.rawValue) s").tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(studio.activity != .idle)
            Text("Preview sends up to the first \(studio.modelPreview.rawValue) seconds of audio to this local server. Export sends the full track. Check the port before you start.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func preset(_ name: String, _ pitch: Float, _ brightness: Float, _ echo: Float) -> some View {
        Button(name) {
            studio.tuning.pitch = pitch
            studio.tuning.brightness = brightness
            studio.tuning.echo = echo
        }
    }

    private func parameter(_ label: String, _ value: Binding<Float>, _ range: ClosedRange<Float>,
                           _ unit: String) -> some View {
        HStack {
            Text(label).frame(width: 84, alignment: .leading)
            QStepSlider(label, value: value, in: range, unit: unit)
                .frame(maxWidth: .infinity, minHeight: 22)
            Text("\(value.wrappedValue > 0 && unit != "%" ? "+" : "")\(Int(value.wrappedValue)) \(unit)")
                .monospacedDigit().frame(width: 58, alignment: .trailing)
        }
    }
}
