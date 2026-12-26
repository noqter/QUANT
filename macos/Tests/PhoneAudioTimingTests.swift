import AVFAudio
import Foundation
import ScreenCaptureKit

/// Simulated network arrivals and an offline render clock. No live audio devices.
@main
struct PhoneAudioTimingTests {
    static let lead = 48 * 60
    static func marker(_ frame: Int) -> Int16 { Int16(frame % 30_000 + 1) }
    static func value(_ frame: Int) -> Float { Float(marker(frame)) / 32768 }

    static func packet(_ offset: Int, _ count: Int) -> Data {
        (offset..<(offset + count)).map { marker($0).littleEndian }.withUnsafeBytes { Data($0) }
    }

    /// Drive the same callback that the AVAudioSourceNode uses and check
    /// that every frame is initialized, including all reported silence.
    static func render(_ playback: BridgePCM.Playback, _ count: Int) -> [Float] {
        let output = AVAudioPCMBuffer(pcmFormat: playback.format!, frameCapacity: AVAudioFrameCount(count))!
        output.frameLength = output.frameCapacity
        let values = output.floatChannelData![0]
        values.update(repeating: .nan, count: count)
        var silent: ObjCBool = false
        var stamp = AudioTimeStamp()
        let status = playback.render(&silent, &stamp, output.frameLength, output.mutableAudioBufferList)
        precondition(status == noErr)
        let samples = Array(UnsafeBufferPointer(start: values, count: count))
        precondition(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
        if silent.boolValue { precondition(samples.allSatisfy { $0 == 0 }) }
        return samples
    }

    /// Each run crosses the physical ring boundary repeatedly. Packet timing
    /// varies by up to 30 ms, including pairs arriving at the same instant.
    static func stream(batch: Int, quantum: Int) {
        let playback = BridgePCM.Playback()
        let jitter = [0, 30, 2, 9, 15, 24, 1, 21, 0, 15]
        let total = 48_000 * 4
        let size = batch * 960
        var next = 0, now = 0, arrival = 0
        var output: [Float] = []
        while now < total + 48 * 200 {
            while next < total {
                let ready = next + size + 48 * (8 + jitter[(next / size) % jitter.count])
                arrival = max(arrival, ready)
                guard arrival <= now else { break }
                playback.append(packet(next, size))
                next += size
            }
            output += render(playback, quantum)
            now += quantum
        }
        let first = ((size + 48 * 8 + quantum - 1) / quantum) * quantum + lead
        precondition(output.prefix(first).allSatisfy { $0 == 0 })
        for frame in 0..<total {
            precondition(output[first + frame] == value(frame),
                         "Loss or reordering @ frame \(frame), batch \(batch), render \(quantum)")
        }
    }

    static func serialUploads() {
        // Simulated POST/response cycle with 3–18 ms each way, plus up to
        // 4 ms browser and 2 ms receiver work. Entries are (render tick,
        // number of 20 ms blocks). A 40 ms hold lost 128 frames at tick 37.
        let arrivals = [3: 1, 6: 1, 7: 1, 9: 1, 12: 1, 15: 1, 16: 1, 18: 1,
                        21: 2, 24: 1, 26: 1, 28: 2, 30: 1, 33: 1, 37: 2]
        let playback = BridgePCM.Playback()
        var sent = 0
        var output: [Float] = []
        for tick in 0..<46 {
            if let batch = arrivals[tick] {
                playback.append(packet(sent, batch * 960))
                sent += batch * 960
            }
            output += render(playback, 512)
        }
        for frame in 0..<sent { precondition(output[3 * 512 + lead + frame] == value(frame)) }
    }

    static func recovery() {
        let playback = BridgePCM.Playback()
        for malformed in [Data(), Data([1]), Data(count: 16_386)] { playback.append(malformed) }
        precondition(render(playback, 256).allSatisfy { $0 == 0 })
        playback.append(packet(0, 960))
        let short = render(playback, lead + 1_200)
        precondition(short[lead - 1] == 0 && short[lead] == value(0) && short[lead + 959] == value(959))
        precondition(short.suffix(192).allSatisfy { $0 == 0 })
        precondition(render(playback, 4_096).allSatisfy { $0 == 0 })
        playback.append(packet(960, 960))
        let afterGap = render(playback, lead + 121)
        precondition(afterGap.prefix(lead).allSatisfy { $0 == 0 } && afterGap[lead] == value(960))

        // A 240 ms delivery burst jumps to live audio with only 80 ms left.
        for index in 0..<12 { playback.append(packet(960 * index, 960)) }
        let tail = render(playback, 3_840)
        for index in 48..<tail.count { precondition(tail[index] == value(8 * 960 + index)) }
        // A much longer stall must never play stale speech on wake.
        for index in 0..<50 { playback.append(packet(index * 960, 960)) }
        precondition(render(playback, 256).suffix(208).allSatisfy { $0 == 0 })
        playback.append(packet(4_000, 960))
        precondition(render(playback, lead + 80).last == value(4_079))
        playback.stop()
        playback.append(packet(1_000, 960))
        precondition(render(playback, 4_096).allSatisfy { $0 == 0 })
    }

    static func offlineEngine() throws {
        let playback = BridgePCM.Playback()
        let format = playback.format!
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        let source = AVAudioSourceNode(format: format, renderBlock: playback.render)
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.5
        precondition(engine.isInManualRenderingMode && engine.manualRenderingMode == .offline)
        try engine.start()
        defer { engine.stop() }
        playback.append(packet(10_000, 2_880))
        let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let status = try engine.renderOffline(4096, to: output)
        precondition(status == .success && output.frameLength == 4096)
        let samples = output.floatChannelData![0]
        precondition(samples[lead - 1] == 0 && abs(samples[lead + 128] - 0.5 * value(10_128)) < 0.0001)
        playback.stop()
        let stopped = try engine.renderOffline(4096, to: output)
        precondition(stopped == .success && (0..<4096).allSatisfy { samples[$0] == 0 })
    }

    static func speaker() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        func stereo(_ offset: Int, _ count: Int) -> AVAudioPCMBuffer {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = buffer.frameCapacity
            for frame in 0..<count {
                buffer.floatChannelData![0][frame] = value(offset + frame)
                buffer.floatChannelData![1][frame] = -value(offset + frame)
            }
            return buffer
        }
        var packets = BridgePCM.SpeakerPackets()
        var input = 0, sent = 0
        for count in [570, 390, 1_450, 1_820, 570, 1_450, 1_820] {
            let packet = try packets.append(stereo(input, count))
            input += count
            let complete = (input - sent) / 960 * 960
            precondition((packet?.count ?? 0) == complete * 4)
            if let packet {
                let expected = try BridgePCM.stereo(stereo(sent, complete))
                precondition(packet == expected)
                sent += complete
            }
        }
        let burst = try packets.append(stereo(input, 48_000))
        let end = (input + 48_000) / 960 * 960
        let recent = try BridgePCM.stereo(stereo(end - 3_840, 3_840))
        precondition(burst == recent)
    }

    /// Simulates Core Media callbacks without creating a stream or opening
    /// an audio device. Odd frame counts also exercise padded planar data.
    static func sample(_ count: Int, at offset: Int = 0, rate: Int = 48_000, channels: UInt32 = 2,
                       interleaved: Bool = false, integer: Bool = false, ready: Bool = true,
                       left: Int16 = 8192, right: Int16 = -16384) throws -> CMSampleBuffer {
        let format = AVAudioFormat(commonFormat: integer ? .pcmFormatInt16 : .pcmFormatFloat32,
                                   sampleRate: Double(rate), channels: channels, interleaved: interleaved)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<Int(channels) {
            let level = channel == 0 ? left : right
            for frame in 0..<count {
                let i = frame * buffer.stride
                if integer { buffer.int16ChannelData![channel][i] = level }
                else { buffer.floatChannelData![channel][i] = Float(level) / 32768 }
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: CMTime(value: Int64(offset), timescale: CMTimeScale(rate)),
                                        decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: format.formatDescription, sampleCount: count,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result)
        guard status == noErr, let result else { throw QError("Could not create synthetic PCM samples.") }
        if ready {
            try result.setDataBuffer(fromAudioBufferList: buffer.audioBufferList,
                                     flags: integer ? .audioBufferListAssure16ByteAlignment : [])
            try result.setDataReadiness(.ready)
        }
        return result
    }

    static func speakerFormats() throws {
        for interleaved in [false, true] {
            for integer in [false, true] {
                for channels: UInt32 in [1, 2] {
                    var packets = BridgePCM.SpeakerPackets()
                    let head = try packets.append(sample(511, channels: channels, interleaved: interleaved, integer: integer))
                    let block = try packets.append(sample(449, at: 511, channels: channels, interleaved: interleaved, integer: integer))
                    let pair: [Int16] = [8192, channels == 1 ? 8192 : -16384]
                    let expected = Array(repeating: pair, count: 960).flatMap { $0 }.withUnsafeBytes { Data($0) }
                    precondition(head == nil && block == expected, "PCM layout or plane padding changed samples")
                }
            }
        }

        for rate in [44_100, 96_000] {
            var packets = BridgePCM.SpeakerPackets()
            var bytes = Data()
            var offset = 0
            while offset < rate {
                let count = min(511, rate - offset)
                if let packet = try packets.append(sample(count, at: offset, rate: rate, channels: 1)) {
                    bytes.append(packet)
                }
                offset += count
            }
            // Only a filter delay and an incomplete final 20 ms block may remain.
            precondition((49...50).contains(bytes.count / 3840) && bytes.count.isMultiple(of: 3840))
            bytes.withUnsafeBytes { raw in
                let levels = raw.bindMemory(to: Int16.self)
                for frame in 128..<(levels.count / 2) {
                    precondition(abs(Int(levels[frame * 2]) - 8192) < 8 && levels[frame * 2] == levels[frame * 2 + 1])
                }
            }
        }

        var packets = BridgePCM.SpeakerPackets()
        _ = try packets.append(sample(480))
        let afterGap = try packets.append(sample(960, at: 48_000, left: 0, right: 0))
        precondition(afterGap == Data(count: 3840), "Old samples replayed after interruption")
    }

    static func speakerStatus() throws {
        let link = BridgeLink { _ in fatalError("Offline test received a network event") }
        link.stop() // Never start a listener or write samples to a pipe.
        defer { withExtendedLifetime(link) {} }
        let capture = BridgeCapture(sound: true, link: link) { fatalError($0) }
        let config = capture.configuration(width: 1920, height: 1080)
        precondition(config.capturesAudio && config.excludesCurrentProcessAudio && !config.captureMicrophone)
        try capture.consume(sample(960), of: .microphone)
        try capture.consume(sample(960), of: .screen)
        precondition(capture.speakerStatus == .waiting)
        try capture.consume(sample(960, left: 0, right: 0), of: .audio)
        precondition(capture.speakerStatus == .silent)
        try capture.consume(sample(960, left: 31, right: -31), of: .audio)
        precondition(capture.speakerStatus == .silent)
        try capture.consume(sample(960, left: 0, right: -32), of: .audio)
        precondition(capture.speakerStatus == .signal)
        try capture.consume(sample(960, ready: false), of: .audio)
        precondition(capture.speakerStatus == .decodeError)
        try capture.consume(sample(960, left: 0, right: .min), of: .audio)
        precondition(capture.speakerStatus == .signal)
        try capture.consume(sample(960, ready: false), of: .audio)
        precondition(capture.speakerStatus == .decodeError)
        try capture.consume(sample(960, left: 0, right: 0), of: .audio)
        precondition(capture.speakerStatus == .silent)

        var meter = BridgeCapture.SpeakerMeter()
        let now = ContinuousClock.now
        meter.update(.signal, at: now)
        meter.update(.silent, at: now + .milliseconds(500))
        precondition(meter.status(at: now + .milliseconds(750)) == .signal)
        precondition(meter.status(at: now + .seconds(1)) == .silent)
        precondition(meter.status(at: now + .seconds(3)) == .waiting)
    }

    static func main() throws {
        for batch in [1, 2, 4] {
            for quantum in [128, 480, 512, 1024] { stream(batch: batch, quantum: quantum) }
        }
        serialUploads()
        recovery()
        try offlineEngine()
        try speaker()
        try speakerFormats()
        try speakerStatus()
        print("Phone mic: 12 simulated 4 s streams, 20–80 ms packets, 0–30 ms jitter, zero missing samples.")
        print("Mixed serial uploads, 60 ms lead, offline source, volume, recovery, stop and 20 ms stereo sender passed.")
        print("Speaker PCM layout, rate conversion, gaps, silence, signal and decoding recovery passed.")
    }
}
