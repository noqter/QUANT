import AppKit
import AVFAudio
import CoreAudio
import CoreImage
import ScreenCaptureKit
import Synchronization

/// Core Audio output selection is scoped to the phone player. No system
/// defaults change, even for an installed virtual loopback device.
struct BridgeRoute: Identifiable {
    let id: AudioDeviceID
    let name: String
    static let system = BridgeRoute(id: 0, name: "System output")

    static func outputs() -> [BridgeRoute] {
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                   mElement: kAudioObjectPropertyElementMain)
        var count: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &property, 0, nil, &count) == noErr,
              count > 0 else { return [system] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(count) / MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyData(systemObject, &property, 0, nil, &count, &ids) == noErr else { return [system] }
        var routes = [system]
        for id in ids where id != 0 {
            property.mSelector = kAudioDevicePropertyStreams
            property.mScope = kAudioDevicePropertyScopeOutput
            guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &count) == noErr, count > 0 else { continue }
            property.mSelector = kAudioObjectPropertyName
            property.mScope = kAudioObjectPropertyScopeGlobal
            var name: Unmanaged<CFString>?
            count = UInt32(MemoryLayout.size(ofValue: name))
            guard AudioObjectGetPropertyData(id, &property, 0, nil, &count, &name) == noErr,
                  let label = name?.takeRetainedValue() else { continue }
            routes.append(BridgeRoute(id: id, name: label as String))
        }
        return routes
    }
}

enum BridgePCM {
    /// A user-triggered check of the actual Mac → phone path. Substitute a
    /// short, faded signal for the live source. Never play it on the Mac.
    static let testTone: [Data] = {
        let frames = 960, count = 18
        return (0..<count).map { block in
            var samples = [Int16](repeating: 0, count: frames * 2)
            for frame in 0..<frames {
                let i = block * frames + frame
                let fade = min(1.0, Double(min(i, frames * count - 1 - i)) / Double(frames))
                let sample = Int16(4096 * fade * sin(2 * .pi * 800 * Double(i) / 48_000)).littleEndian
                samples[frame * 2] = sample
                samples[frame * 2 + 1] = sample
            }
            return samples.withUnsafeBytes { Data($0) }
        }
    }()

    /// mobile.html sends signed little-endian 16-bit mono at 48 kHz.
    static func microphone(_ bytes: Data, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard !bytes.isEmpty, bytes.count <= 16_384, bytes.count.isMultiple(of: 2),
              format.sampleRate == 48_000, format.channelCount == 1, format.commonFormat == .pcmFormatFloat32,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(bytes.count / 2)),
              let samples = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = buffer.frameCapacity
        bytes.withUnsafeBytes { source in
            for index in 0..<Int(buffer.frameLength) {
                let value = source.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                samples[index] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        return buffer
    }

    /// The mobile speaker expects interleaved stereo. ScreenCaptureKit normally
    /// provides planar float samples, even if the current hardware rate differs.
    static func stereo(_ buffer: AVAudioPCMBuffer) throws -> Data {
        guard buffer.format.sampleRate == 48_000, buffer.format.channelCount == 2,
              let channels = buffer.floatChannelData else { throw QError("Expected 48 kHz stereo system audio.") }
        var result = [Int16](repeating: 0, count: Int(buffer.frameLength) * 2)
        for index in 0..<Int(buffer.frameLength) {
            for channel in 0..<2 {
                let value = channels[channel][index * buffer.stride]
                let clamped = value.isFinite ? min(1, max(-1, value)) : 0
                result[2 * index + channel] = Int16(clamping: Int(clamped * 32768)).littleEndian
            }
        }
        return result.withUnsafeBytes { Data($0) }
    }

    /// Send complete 20 ms blocks together when one capture callback spans
    /// several. Bound a delayed callback to the most recent 80 ms of audio.
    struct SpeakerPackets {
        private static let block = 960 * 2 * MemoryLayout<Int16>.size
        private var pending = Data()
        private var converter: AVAudioConverter?
        private var expectedTime: CMTime = .invalid

        /// Read the actual layout supplied by Core Media. Each plane is only
        /// borrowed for the synchronous conversion inside withAudioBufferList.
        mutating func append(_ sample: CMSampleBuffer) throws -> Data? {
            guard sample.isValid, sample.numSamples > 0 else { return nil } // Timing markers.
            guard sample.dataReadiness == .ready, let description = sample.formatDescription,
                  description.mediaType == .audio,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  asbd.mFormatID == kAudioFormatLinearPCM, (1...2).contains(asbd.mChannelsPerFrame),
                  (8_000...192_000).contains(asbd.mSampleRate), Double(sample.numSamples) <= asbd.mSampleRate,
                  (1...16).contains(asbd.mBytesPerFrame) else {
                throw QError("Could not read the system audio format.")
            }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            let start = sample.presentationTimeStamp
            // Never prepend an old partial block after an interruption.
            if expectedTime.isNumeric, start.isNumeric, abs((start - expectedTime).seconds) > 0.08 {
                self = Self()
            }
            expectedTime = start + CMTime(seconds: Double(sample.numSamples) / format.sampleRate, preferredTimescale: 1_000_000)
            return try sample.withAudioBufferList(flags: .audioBufferListAssure16ByteAlignment) { list, _ in
                guard let input = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: list.unsafePointer),
                      input.frameCapacity >= sample.numSamples else { throw QError("Incomplete system audio buffer.") }
                input.frameLength = AVAudioFrameCount(sample.numSamples)
                return try append(input)
            }
        }

        /// ScreenCaptureKit normally delivers the requested stereo Float32.
        /// Reuse a converter for other PCM layouts so fractional frames and
        /// filter history survive across callbacks, including 44.1 kHz input.
        private mutating func normalize(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
            let source = input.format
            if source.sampleRate == 48_000, source.channelCount == 2, source.commonFormat == .pcmFormatFloat32 {
                converter = nil
                return input
            }
            if converter?.inputFormat != source {
                guard let target = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2),
                      let next = AVAudioConverter(from: source, to: target) else {
                    throw QError("Unsupported system audio format.")
                }
                next.primeMethod = .none
                if source.channelCount == 1 { next.channelMap = [0, 0] }
                converter = next
            }
            let capacity = ceil(Double(input.frameLength) * 48_000 / source.sampleRate) + 32
            guard let converter, let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                                                frameCapacity: AVAudioFrameCount(capacity)) else {
                throw QError("Could not allocate the system audio buffer.")
            }
            var used = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, flag in
                if used { flag.pointee = .noDataNow; return nil }
                used = true
                flag.pointee = .haveData
                return input
            }
            guard status != .error else { throw error ?? QError("Could not convert system audio.") }
            return output
        }

        mutating func append(_ buffer: AVAudioPCMBuffer) throws -> Data? {
            pending.append(try BridgePCM.stereo(normalize(buffer)))
            let complete = pending.count / Self.block * Self.block
            guard complete > 0 else { return nil }
            defer { pending.removeFirst(complete) }
            return pending.prefix(complete).suffix(4 * Self.block)
        }
    }

    /// One serial producer writes the phone's PCM. The audio render thread
    /// alone advances the reader. A slow output device can hold its own audio
    /// without tying up slots for subsequent network packets.
    final class Playback: @unchecked Sendable {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)
        private static let capacity = 32_768
        // A second upload waits for the previous HTTP response. Allow 60 ms
        // for variance across both trips and one hardware render interval.
        private static let lead = 48 * 60
        private static let limit = 48 * 180
        private let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        private let written = Atomic<Int>(0)
        private let read = Atomic<Int>(0)
        private let overflow = Atomic<Bool>(false)
        private let stopped = Atomic<Bool>(false)
        private var waiting = lead
        private var last: Float = 0

        init() { samples.initialize(repeating: 0, count: Self.capacity) }
        deinit { samples.deallocate() }

        var isStopped: Bool { stopped.load(ordering: .acquiring) }
        func stop() { stopped.store(true, ordering: .releasing) }

        func append(_ bytes: Data) {
            guard !isStopped, let format, let buffer = BridgePCM.microphone(bytes, format: format),
                  let source = buffer.floatChannelData?[0] else { return }
            defer { withExtendedLifetime(buffer) {} }
            let count = Int(buffer.frameLength)
            let end = written.load(ordering: .relaxed)
            guard end + count - read.load(ordering: .acquiring) <= Self.capacity else {
                // A suspended renderer has missed over half a second. Discard
                // the stale backlog when it wakes, without racing a reader.
                overflow.store(true, ordering: .releasing)
                return
            }
            let offset = end % Self.capacity
            let first = min(count, Self.capacity - offset)
            samples.advanced(by: offset).update(from: source, count: first)
            if first < count { samples.update(from: source.advanced(by: first), count: count - first) }
            written.store(end + count, ordering: .releasing)
        }

        // No allocations, locks or dispatch in the audio callback.
        func render(_ silence: UnsafeMutablePointer<ObjCBool>, _: UnsafePointer<AudioTimeStamp>,
                    _ frames: AVAudioFrameCount, _ output: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
            let count = Int(frames)
            guard output.pointee.mNumberBuffers == 1, output.pointee.mBuffers.mNumberChannels == 1,
                  Int(output.pointee.mBuffers.mDataByteSize) >= count * MemoryLayout<Float>.size,
                  let target = output.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else {
                return kAudio_ParamError
            }
            target.update(repeating: 0, count: count)
            silence.pointee = true
            guard count > 0, !isStopped else { return noErr }
            let expired = overflow.exchange(false, ordering: .acquiringAndReleasing)
            let end = written.load(ordering: .acquiring)
            var start = expired ? end : read.load(ordering: .relaxed)
            let skipped = end - start > Self.limit
            if skipped {
                // Catch up to live speech after a burst. Preserve enough
                // audio for the next phone upload, even when it batches.
                start = end - 48 * 80
                waiting = 0
            }
            // Count down in sample frames so one batched 80 ms upload gets
            // the same jitter protection as four individual 20 ms packets.
            if start == end { waiting = Self.lead }
            let delay = min(count, waiting)
            if start < end { waiting -= delay }
            let copied = min(count - delay, end - start)
            if copied > 0 {
                let offset = start % Self.capacity
                let first = min(copied, Self.capacity - offset)
                let destination = target.advanced(by: delay)
                destination.update(from: samples.advanced(by: offset), count: first)
                if first < copied { destination.advanced(by: first).update(from: samples, count: copied - first) }
                if skipped { smooth(destination, count: copied, from: last) }
                silence.pointee = false
            }
            read.store(start + copied, ordering: .releasing)
            let filled = copied == 0 ? 0 : delay + copied
            if filled < count {
                if filled > 0 { waiting = Self.lead }
                let previous = filled == 0 ? last : target[filled - 1]
                if previous != 0 {
                    smooth(target.advanced(by: filled), count: count - filled, from: previous)
                    silence.pointee = false
                }
            }
            last = target[count - 1]
            return noErr
        }

        /// A 1 ms transition avoids a step at a gap or discontinuity.
        private func smooth(_ target: UnsafeMutablePointer<Float>, count: Int, from level: Float) {
            let length = min(count, 48)
            for index in 0..<length {
                let fraction = Float(index + 1) / Float(length)
                target[index] = level + (target[index] - level) * fraction
            }
        }
    }
}

final class BridgePlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "quant.bridge.playback", qos: .userInitiated)
    private let playback = BridgePCM.Playback()
    // Bounds work waiting for engine setup or decoding only. Release each
    // slot as soon as its samples have been copied to the render buffer.
    private let pending = DispatchSemaphore(value: 8)
    private var engine: AVAudioEngine?
    private let failure: @MainActor (String) -> Void

    init(route: AudioDeviceID, volume: Float, failure: @escaping @MainActor (String) -> Void) {
        self.failure = failure
        queue.async { [self] in
            guard !playback.isStopped else { return }
            do {
                let engine = AVAudioEngine()
                if route != 0 {
                    var device = route
                    guard let unit = engine.outputNode.audioUnit,
                          AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                               &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else {
                        throw QError("Cannot route audio to this output. Choose a different device.")
                    }
                }
                let deviceFormat = engine.outputNode.outputFormat(forBus: 0)
                guard deviceFormat.channelCount > 0, deviceFormat.sampleRate > 0,
                      let mono = playback.format else {
                    throw QError("Audio output unavailable. Check your sound settings.")
                }
                let player = AVAudioSourceNode(format: mono, renderBlock: playback.render)
                engine.attach(player)
                engine.connect(player, to: engine.mainMixerNode, format: mono)
                engine.mainMixerNode.outputVolume = volume
                guard !playback.isStopped else { return }
                try engine.start()
                self.engine = engine
            } catch {
                playback.stop()
                DispatchQueue.main.async { failure(error.localizedDescription) }
            }
        }
    }

    func play(_ bytes: Data) {
        guard !playback.isStopped, pending.wait(timeout: .now()) == .success else { return }
        let deadline = DispatchTime.now() + .milliseconds(160)
        queue.async { [self] in
            defer { pending.signal() }
            guard !playback.isStopped, let engine, DispatchTime.now() <= deadline else { return }
            guard engine.isRunning else {
                playback.stop()
                DispatchQueue.main.async { [failure] in failure("Audio output changed. Start a new session.") }
                return
            }
            playback.append(bytes)
        }
    }

    func volume(_ value: Float) {
        queue.async { [self] in engine?.mainMixerNode.outputVolume = value }
    }

    func stop() {
        playback.stop()
        queue.async { [self] in
            engine?.stop()
            engine = nil
        }
    }
}

/// Exactly one SCStream output is attached. Speaker sessions do not deliver
/// screen frames, display sessions do not capture audio, and neither uses a mic.
final class BridgeCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    enum SpeakerStatus: Sendable { case waiting, silent, signal, decodeError }

    /// Only timestamps cross from the sample queue to the UI. A short hold
    /// keeps the indicator steady in pauses between words.
    struct SpeakerMeter {
        private var received: ContinuousClock.Instant?
        private var signal: ContinuousClock.Instant?
        private var failed = false

        mutating func update(_ status: SpeakerStatus, at now: ContinuousClock.Instant = .now) {
            failed = status == .decodeError
            received = now
            if status == .signal { signal = now }
            if failed { signal = nil }
        }

        func status(at now: ContinuousClock.Instant = .now) -> SpeakerStatus {
            if failed { return .decodeError }
            guard let received, now - received < .seconds(2) else { return .waiting }
            if let signal, now - signal < .milliseconds(800) { return .signal }
            return .silent
        }
    }

    private let meter = Mutex(SpeakerMeter())
    var speakerStatus: SpeakerStatus { meter.withLock { $0.status() } }

    private let queue = DispatchQueue(label: "quant.bridge.capture", qos: .userInitiated)
    private let sound: Bool
    private weak var link: BridgeLink?
    private let failure: @MainActor (String) -> Void
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var speaker = BridgePCM.SpeakerPackets()
    private var sendingTone = false
    private var mirrorGeneration: UInt32 = 0
    private var encoder: BridgeMirrorEncoder?
    private var needsKey = false
    private var lastScreen: CVPixelBuffer?

    init(sound: Bool, link: BridgeLink, failure: @escaping @MainActor (String) -> Void) {
        self.sound = sound
        self.link = link
        self.failure = failure
    }

    func makeStream(displayID: CGDirectDisplayID) async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = sound ? content.displays.first : content.displays.first(where: { $0.displayID == displayID }) else {
            throw QError("Display unavailable. Reconnect it and try again.")
        }
        // System sound is application-scoped. Include even apps without a
        // visible window, leaving QUANT out via excludesCurrentProcessAudio.
        let filter = sound ? SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
                           : SCContentFilter(display: display, excludingWindows: [])
        let config = configuration(width: display.width, height: display.height)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: sound ? .audio : .screen, sampleHandlerQueue: queue)
        return stream
    }

    func configuration(width: Int, height: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.streamName = sound ? "QUANT Wi-Fi Speaker" : "QUANT Display Mirror"
        config.capturesAudio = sound
        config.captureMicrophone = false
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.showsCursor = !sound
        config.minimumFrameInterval = CMTime(value: 1, timescale: sound ? 1 : 30)
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_32BGRA
        // Preserve the display aspect ratio, including portrait monitors.
        // AVC Level 3.1 allows up to 3,600 16 × 16 blocks at 30 Hz.
        let longest = Double(max(1, width, height))
        var limit = min(1280.0, longest)
        repeat {
            let ratio = limit / longest
            config.width = sound ? 16 : max(2, Int(Double(width) * ratio) & ~1)
            config.height = sound ? 16 : max(2, Int(Double(height) * ratio) & ~1)
            limit -= 8
        } while ((config.width + 15) / 16) * ((config.height + 15) / 16) > 3600
        return config
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [failure] in failure(error.localizedDescription) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        do {
            try consume(sample, of: type)
        } catch {
            DispatchQueue.main.async { [failure] in failure(error.localizedDescription) }
        }
    }

    func sendTestTone() {
        guard sound else { return }
        queue.async { [weak self] in
            guard let self, !sendingTone else { return }
            sendingTone = true
            let blocks = BridgePCM.testTone
            let start = DispatchTime.now()
            for (index, block) in blocks.enumerated() {
                let due = start + .milliseconds(20 * index)
                queue.asyncAfter(deadline: due) { [weak self] in
                    guard let self, DispatchTime.now() < due + .milliseconds(80) else { return }
                    link?.send("sound", value: block.base64EncodedString())
                }
            }
            queue.asyncAfter(deadline: start + .milliseconds(20 * blocks.count)) { [weak self] in
                self?.speaker = BridgePCM.SpeakerPackets()
                self?.sendingTone = false
            }
        }
    }

    /// The sample queue delivers each stream serially so partial PCM blocks keep their order.
    func consume(_ sample: CMSampleBuffer, of type: SCStreamOutputType) throws {
        guard let link else { return }
        if sound, type == .audio {
            guard !sendingTone else { return }
            do {
                guard let packet = try speaker.append(sample) else { return }
                // Match mobile.html's ~−60 dBFS indicator. Send quiet audio
                // unchanged, including silence, to maintain the phone clock.
                let active = packet.withUnsafeBytes { bytes in
                    bytes.bindMemory(to: Int16.self).contains { $0.magnitude >= 32 }
                }
                meter.withLock { $0.update(active ? .signal : .silent) }
                link.send("sound", value: packet.base64EncodedString())
            } catch {
                // A failed callback can be transient during a route change.
                // Drop just that callback and let valid samples resume playback.
                speaker = BridgePCM.SpeakerPackets()
                meter.withLock { $0.update(.decodeError) }
            }
        } else if !sound, type == .screen {
            guard sample.isValid, sample.dataReadiness == .ready,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: raw) else { return }
            if status == .blank || status == .suspended || status == .stopped {
                throw QError("Display sharing was interrupted.")
            }
            guard status == .complete, let frame = sample.imageBuffer else { return }
            lastScreen = frame
            try sendScreen(frame, to: link)
        }
    }

    /// A completely static desktop may not trigger a new SCStream sample.
    /// Reuse the last captured buffer on codec switches and visibility changes.
    func setMirrorVideo(_ generation: UInt32) {
        guard !sound else { return }
        queue.async { [weak self] in
            guard let self, let link = self.link else { return }
            self.mirrorGeneration = generation
            self.encoder = generation == 0 ? nil : BridgeMirrorEncoder()
            self.needsKey = true
            guard let frame = self.lastScreen else { return }
            do { try self.sendScreen(frame, to: link) }
            catch { DispatchQueue.main.async { [failure = self.failure] in failure(error.localizedDescription) } }
        }
    }

    private func sendScreen(_ frame: CVPixelBuffer, to link: BridgeLink) throws {
        if mirrorGeneration != 0 {
            guard let encoder else { return }  // Await the JPEG fallback request.
            do {
                let unit = try encoder.encode(frame, forceKey: needsKey)
                let prefix = String(mirrorGeneration) + (unit.key ? ":1:" : ":2:")
                needsKey = !link.enqueue("mirrorVideo", value: prefix + unit.data.base64EncodedString())
            } catch {
                self.encoder = nil
                link.send("mirrorError", value: String(mirrorGeneration))
            }
        } else {
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            guard let jpeg = context.jpegRepresentation(of: CIImage(cvPixelBuffer: frame),
                        colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                        options: [quality: 0.55]) else { throw QError("Could not encode the display frame.") }
            link.send("frame", value: jpeg.base64EncodedString())
        }
    }
}
