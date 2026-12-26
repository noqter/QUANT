import Darwin
import Foundation
import AVFoundation
import AudioToolbox

/// Standalone fixtures using synthetic audio and a short-lived 127.0.0.1 listener.
/// Pass a writable scratch directory as the sole argument.
/// No microphone, speaker, privacy prompts or user files are used by this executable.
@main
enum MicrophoneTests {
    static func require(_ condition: Bool, _ explanation: String) throws {
        if !condition { throw QError(explanation) }
    }

    static func buffer(rate: Double = 48_000, seconds: Double = 1, channels: UInt32 = 1,
                       amplitude: Float = 0.2) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
        let count = UInt32((rate * seconds).rounded())
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
        samples.frameLength = count
        for frame in 0..<Int(count) {
            samples.floatChannelData![0][frame] = amplitude * sin(Float(Double(frame) * 2 * .pi * 440 / rate))
            if channels == 2 { samples.floatChannelData![1][frame] = 0 }
        }
        return samples
    }

    static func save(_ buffer: AVAudioPCMBuffer, _ url: URL) throws {
        var settings = buffer.format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
        file.close()
    }

    static func read(_ url: URL, channels: UInt32 = 1, frames: Int64 = 48_000) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        try require(file.fileFormat.sampleRate == 48_000, "Wrong sample rate")
        try require(file.fileFormat.channelCount == channels, "Wrong channel count")
        try require(file.fileFormat.commonFormat == .pcmFormatInt16, "Expected 16-bit PCM")
        try require(file.length == frames, "Expected \(frames) frames, got \(file.length)")
        let samples = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))!
        try file.read(into: samples)
        if channels == 2 {
            let right = UnsafeBufferPointer(start: samples.floatChannelData![1], count: Int(frames))
            try require(right.allSatisfy { abs($0) < 0.001 }, "Unexpected audio on the silent right channel")
        }
        return Array(UnsafeBufferPointer(start: samples.floatChannelData![0], count: Int(samples.frameLength)))
    }

    static func frequency(_ samples: [Float]) -> Int {
        let middle = samples[12_000..<36_000]
        return 2 * zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    }

    static func magnitude(_ samples: [Float], at hz: Double, start: Int = 12_000) -> Double {
        var real = 0.0, imag = 0.0
        for i in start..<(start + 24_000) {
            let phase = Double(i) * 2 * Double.pi * hz / 48_000
            real += Double(samples[i]) * cos(phase)
            imag += Double(samples[i]) * sin(phase)
        }
        return hypot(real, imag) / 12_000
    }

    static func checkMutedMonitor(at url: URL) throws {
        let signal = buffer(seconds: 1.25)
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: signal.format, maximumFrameCount: 4096)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let chain = try MicChain(engine: engine, source: player, sourceFormat: signal.format,
                                 format: signal.format, voice: false, tuning: .init())
        engine.mainMixerNode.outputVolume = 0
        let take = MicTake()
        try take.begin(at: url)
        try chain.observe(take)
        defer { player.stop(); engine.stop(); chain.stopObserving() }
        player.scheduleBuffer(signal, at: nil)
        try engine.start()
        player.play()
        let out = AVAudioPCMBuffer(pcmFormat: signal.format, frameCapacity: 4096)!
        var frames: UInt32 = 0
        while frames < 48_523 {
            try require(try engine.renderOffline(min(2448, 48_523 - frames), to: out) == .success, "Manual rendering failed")
            let samples = UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))
            try require(samples.allSatisfy { $0 == 0 }, "Muted monitor leaked output")
            frames += out.frameLength
            if frames < 48_000 { _ = chain.drain() }
        }
        engine.stop()
        let last = chain.stopObserving()
        try require(last?.peakDB ?? -80 > -20, "Muted monitor also muted the recording")
        try require(last?.seconds == 48_523.0 / 48_000, "Lost final partial audio block")
        try require(try take.finish().url == url, "Missing monitored recording")
        let written = try read(url, frames: 48_523)
        try require((written.suffix(523).max() ?? 0) > 0.19, "Saved silence instead of the last audio block")
    }

    static func main() async {
        do { try await run() }
        catch {
            print("FAIL microphone tests: \(error.localizedDescription)")
            Darwin.exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        try require(args.count == 2 || (args.count == 3 && args[1] == "-outputDirectory"), "Pass a scratch directory.")
        let dir = URL(fileURLWithPath: args[args.count - 1], isDirectory: true)
            .appendingPathComponent("quant-mic-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        func url(_ name: String) -> URL { dir.appendingPathComponent(name + ".wav") }

        try checkMutedMonitor(at: url("monitor"))
        try await testLiveControls(destination: url("live-controls"))
        try await testLiveVoice(rate: 48_000, channels: 1, initialPitch: 0, destination: url("voice-mono"))
        try await testLiveVoice(rate: 44_100, channels: 2, initialPitch: -12, destination: url("voice-stereo"))
        try await testVoiceInputContinuity(destination: url("voice-input"))
        try await checkGainSweep()
        try checkCaptureOverflow(at: url("partial"))
        let capture = MicTake()
        let chunk = buffer(seconds: 0.5)
        let original = url("capture")
        try capture.begin(at: original)
        let first = capture.consume(chunk)
        try require(abs(first.peakDB + 13.98) < 0.05 && first.seconds == 0.5, "Incorrect meter")
        capture.setPaused(true)
        try require(capture.consume(chunk).seconds == 0.5, "Pause wrote audio")
        capture.setPaused(false)
        try require(capture.consume(chunk).seconds == 1, "Resume did not write audio")
        let completed = try capture.finish()
        try require(completed.url == original && completed.error == nil, "Missing capture")
        try require(try capture.finish().url == nil, "Closing twice returned a stale recording")
        try require(abs(frequency(try read(original)) - 440) <= 2, "Wrong capture audio")
        try capture.begin(at: url("empty"))
        do { _ = try capture.finish(); throw QError("Empty capture accepted") }
        catch let error as QError { try require(error.message.contains("No samples"), error.message) }
        try require(!FileManager.default.fileExists(atPath: url("empty").path), "Empty file left behind")
        try capture.begin(at: url("changed-format"))
        try require(capture.consume(buffer(rate: 44_100)).error != nil, "Format change went unnoticed")
        _ = try? capture.finish()
        try require(!FileManager.default.fileExists(atPath: url("changed-format").path), "Invalid recording left behind")
        try capture.begin(at: url("interrupted"))
        _ = capture.consume(chunk)
        let integerFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000,
                                          channels: 1, interleaved: true)!
        let unexpected = AVAudioPCMBuffer(pcmFormat: integerFormat, frameCapacity: 32)!
        unexpected.frameLength = 32
        let changed = capture.consume(unexpected)
        try require(changed.error != nil && changed.seconds == 0.5, "A mid-take format change was ignored")
        capture.setPaused(true)
        let partial = try capture.finish()
        try require(partial.url == url("interrupted") && partial.error == changed.error,
                    "Stopping immediately after pause lost the partial recording or its warning")
        let retained = try read(url("interrupted"), frames: 24_000)
        try require((retained.max() ?? 0) > 0.19, "Saved silence on interruption")
        print("PASS pause and immediate stop retain the error and all 24,000 pre-interruption frames")

        let renderer = MicRenderer()
        let stereo = url("stereo")
        try save(buffer(rate: 44_100, channels: 2), stereo)
        try await renderer.render(input: stereo, output: url("boost"), tuning: .init(gain: 6), preview: false)
        let boost = try read(url("boost"), channels: 2)
        try require(abs(frequency(boost) - 440) <= 2, "Pitch changed during resampling")
        try require(abs((boost.max() ?? 0) - 0.4) < 0.02, "Wrong gain")
        try require(abs(boost.last ?? 0) > 0.002, "Unexpected silence at end")

        try await renderer.render(input: original, output: url("pitch"), tuning: .init(pitch: 12), preview: false)
        let pitch = try read(url("pitch"))
        try require(abs(frequency(pitch) - 880) <= 12, "Wrong shifted frequency \(frequency(pitch))")

        let settings = MicTuning(lowCut: true, level: true, gate: true, pitch: -3, brightness: 3, echo: 30)
        try await renderer.render(input: original, output: url("effects"), tuning: settings, preview: false)
        let effects = try read(url("effects"), frames: 56_656)
        try require((effects.suffix(3000).max() ?? 0) > 0.01, "Echo tail missing")
        try require((effects.max() ?? 0) < 1, "Output exceeds full scale")
        try await testEffectContent(renderer: renderer, dir: dir)

        try save(buffer(rate: 16_000, seconds: 21), url("long"))
        try await renderer.render(input: url("long"), output: url("preview"), tuning: .init(), preview: true)
        _ = try read(url("preview"), frames: 960_000)

        let task = Task {
            try await renderer.render(input: url("long"), output: url("cancel"), tuning: settings, preview: false) { value in
                if value > 0.2 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { try await task.value; throw QError("Render ignored cancellation") }
        catch is CancellationError {}
        try require(!FileManager.default.fileExists(atPath: url("cancel").path), "Cancelled file left behind")
        do {
            try await renderer.render(input: stereo, output: original, tuning: .init(), preview: false)
            throw QError("Existing file overwritten")
        } catch let error as QError { try require(error.message.contains("already exists"), error.message) }
        _ = try read(original)
        try await testLocalModel(renderer: renderer, stereo: stereo, long: url("long"), dir: dir)
        try testLocalStream(timeout: false)
        try testLocalStream(timeout: true)
        try await testLoopback(renderer: renderer, dir: dir)
        print("PASS local w-okada packet format, opt-in, downmix, preview limit, redirects, validation and timeout")
        print("PASS mic WAV, monitor isolation, pause/resume, meter, resampling, gain, pitch, echo, preview and cancellation")
    }
}

/// Deterministic memory-only replacement for the user's optional model server.
private final class VoiceFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var packets = 0
    private var last = Data()
    private let expectedPort: UInt16
    private let invert: Bool
    init(port: UInt16 = 18888, invert: Bool = false) {
        expectedPort = port
        self.invert = invert
    }
    var count: Int { lock.withLock { packets } }
    var paddingIsSilent: Bool { lock.withLock { last.suffix(2_304).allSatisfy { $0 == 0 } } }

    static func response(_ audio: Data, status: String = "200 OK") -> Data {
        let json = "{\"changedVoiceBase64\":\"\(audio.base64EncodedString())\"}"
        return Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\n\r\n\(json)".utf8)
    }

    func handle(_ port: UInt16, _ request: Data) throws -> Data {
        try lock.withLock {
            packets += 1
            guard port == expectedPort, let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                throw QError("Wrong packet destination")
            }
            let head = String(decoding: request[..<end.lowerBound], as: UTF8.self)
            let body = request[end.upperBound...]
            let expected = "POST /test HTTP/1.1\r\nHost: 127.0.0.1:\(expectedPort)\r\nConnection: close\r\n"
                + "Content-Type: application/json\r\nContent-Length: \(body.count)"
            guard head == expected,
                  let fields = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  fields.count == 2, fields["timestamp"] as? Int == packets,
                  let encoded = fields["buffer"] as? String, let data = Data(base64Encoded: encoded),
                  data.count == 12_288 else { throw QError("Invalid 6144-sample voice packet") }
            last = data
            return Self.response(invert ? Data(data.map { ~$0 }) : data)
        }
    }
}

private extension MicrophoneTests {
    static func testLocalModel(renderer: MicRenderer, stereo: URL, long: URL, dir: URL) async throws {
        let address = MicLoopback.endpoint(port: 18888)
        try require(address.sin_family == AF_INET && address.sin_port.bigEndian == 18888 &&
                    address.sin_addr.s_addr.bigEndian == 0x7f00_0001, "Unexpected local model address")
        for invalid in ["", "+1", "-1", "0", "65536", "127.0.0.1:80", "8/0", "18888\r\n", "８０"] {
            try require(MicAI.parsePort(invalid) == nil, "Invalid port accepted")
        }
        try require(MicAI.parsePort("1") == 1 && MicAI.parsePort("65535") == 65535, "Valid port rejected")
        let frame = Data([0, 0, 128, 255])
        let replies = [
            VoiceFixture.response(frame, status: "302 Found\r\nLocation: https://example.invalid/"),
            VoiceFixture.response(frame, status: "2000"),
            VoiceFixture.response(Data()),
            VoiceFixture.response(Data([0])),
            VoiceFixture.response(Data(repeating: 0, count: 24_578)),
            Data("HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n".utf8),
            Data("HTTP/1.1 200 OK\r\nContent-Length: 262144\r\n\r\n".utf8),
            Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}".utf8),
            Data("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n{}".utf8),
            Data("HTTP/1.1 200 OK\r\n\r\n{\"changedVoiceBase64\":\"@invalid\"}".utf8),
            Data(repeating: 0, count: 262_145)
        ]
        for reply in replies {
            try require((try? MicAI.decode(reply)) == nil, "Accepted an invalid local model response")
        }
        try require(try MicAI.header(Data("HTTP/1.1 200 OK\r\nContent-Len".utf8)) == nil,
                    "Incomplete headers should not be parsed yet")
        try require(try MicAI.decode(VoiceFixture.response(frame)) == frame, "Valid model response rejected")

        let fixture = VoiceFixture()
        let model = try MicAI(port: "18888") { try fixture.handle($0, $1) }
        try require(fixture.count == 0, "Server contacted without an action")
        let output = dir.appendingPathComponent("converted.wav")
        let ignored = MicTuning(gain: 16, lowCut: true, level: true, pitch: 12, echo: 40)
        try await renderer.render(input: stereo, output: output, tuning: ignored, preview: false, model: model)
        try require(fixture.count == 8 && fixture.paddingIsSilent, "Bad packet count or final padding")
        let audio = try read(output)
        try require(abs(frequency(audio) - 440) <= 2, "Unrequested pitch effect")
        try require(abs((audio.max() ?? 0) - 0.1) < 0.01, "Incorrect model downmix or unrequested gain")

        let previewFixture = VoiceFixture()
        let previewModel = try MicAI(port: "18888") { try previewFixture.handle($0, $1) }
        let preview = dir.appendingPathComponent("model-preview.wav")
        try await renderer.render(input: long, output: preview, tuning: .init(), preview: true, model: previewModel)
        try require(previewFixture.count == 40, "Default preview sent more than the first five seconds")
        _ = try read(preview, frames: 240_000)
        for choice in [MicModelPreview.medium, .full] {
            let fixture = VoiceFixture()
            let model = try MicAI(port: "18888") { try fixture.handle($0, $1) }
            let output = dir.appendingPathComponent("model-preview-\(choice.rawValue).wav")
            try await renderer.render(input: long, output: output, tuning: .init(), preview: true,
                                      model: model, modelPreview: choice)
            let frames = Int64(choice.rawValue) * 48_000
            try require(fixture.count == (frames + 6143) / 6144, "Sent audio outside the chosen preview")
            _ = try read(output, frames: frames)
        }
        let fullFixture = VoiceFixture()
        let fullModel = try MicAI(port: "18888") { try fullFixture.handle($0, $1) }
        let export = dir.appendingPathComponent("model-full.wav")
        try await renderer.render(input: long, output: export, tuning: .init(), preview: false, model: fullModel)
        try require(fullFixture.count == 165, "Preview length limited a full export")
        _ = try read(export, frames: 1_008_000)
        print("PASS model previews at 5, 10 and 20 seconds, complete 21-second export")

        let interrupted = dir.appendingPathComponent("model-error.wav")
        let invalid = try MicAI(port: "18888") { _, _ in VoiceFixture.response(frame, status: "301 Moved") }
        do {
            try await renderer.render(input: stereo, output: interrupted, tuning: .init(), preview: false, model: invalid)
            throw QError("Accepted HTTP redirect")
        } catch let error as QError { try require(error.message.contains("rejected"), error.message) }
        try require(!FileManager.default.fileExists(atPath: interrupted.path), "Failed model export not removed")
    }

    /// AF_UNIX socket pairs have no address, network or listening service.
    static func testLocalStream(timeout: Bool) throws {
        var sockets: [Int32] = [-1, -1]
        try require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0, "Could not create fixture pipe")
        defer { for socket in sockets { Darwin.close(socket) } }
        let request = Data("offline fixture".utf8)
        if timeout {
            do {
                _ = try MicLoopback.exchange(sockets[0], request: request, until: .now + .milliseconds(25))
                throw QError("Missing connection timeout")
            } catch let error as QError { try require(error.message.contains("timed out"), error.message) }
        } else {
            let response = VoiceFixture.response(Data([8, 0]))
            let count = response.withUnsafeBytes { Darwin.send(sockets[1], $0.baseAddress, $0.count, 0) }
            try require(count == response.count, "Incomplete response fixture")
            Darwin.shutdown(sockets[1], SHUT_WR)
            let received = try MicLoopback.exchange(sockets[0], request: request, until: .now + .seconds(1))
            try require(received == response, "Local stream response mismatch")
            var bytes = Data(count: request.count)
            let sent = bytes.withUnsafeMutableBytes { Darwin.recv(sockets[1], $0.baseAddress, $0.count, 0) }
            try require(sent == request.count && bytes == request, "Local stream request mismatch")
        }
    }
}

private final class MicReadings: @unchecked Sendable {
    private let lock = NSLock()
    private var data = [MicReading]()
    func append(_ value: MicReading) { lock.withLock { data.append(value) } }
    var events: [MicReading] { lock.withLock { data } }
}

private extension MicrophoneTests {
    /// A synthetic input node exercises the microphone side of AVAudioEngine
    /// without enabling a device. Abrupt bypass changes create a large step in
    /// this continuous 110 Hz tone when the slider crosses zero.
    static func testVoiceInputContinuity(destination: URL) async throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let input = engine.inputNode
        let signal = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var cursor = 0
        try require(input.setManualRenderingInputPCMFormat(format) { count in
            guard count <= signal.frameCapacity else { return nil }
            signal.frameLength = count
            for i in 0..<Int(count) {
                signal.floatChannelData![0][i] = Float(0.25 * sin(Double(cursor + i) * 2 * .pi * 110 / 48_000))
            }
            cursor += Int(count)
            return signal.audioBufferList
        }, "Manual voice input unavailable")
        let live = MicLiveEngine()
        try await live.start(engine: engine, source: input, format: format, voice: true,
                             tuning: .init(), destination: destination) { _ in }
        defer { engine.stop() }
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        let pitches: [Float] = [0, -5, 0, 5, 0, -12, 0, 12, 0]
        let blocks = 27
        for pitch in pitches {
            try await live.apply(.init(pitch: pitch))
            for _ in 0..<blocks {
                try require(try engine.renderOffline(512, to: block) == .success && block.frameLength == 512,
                            "Voice input failed to render")
            }
        }
        let result = try await live.stop()
        try require(result.url == destination && result.error == nil, "Voice input recording failed")
        let saved = try read(destination, frames: Int64(pitches.count * blocks * 512))
        let maximumStep = zip(saved, saved.dropFirst()).reduce(Float(0)) { max($0, abs($1.1 - $1.0)) }
        try require((saved.max() ?? 0) > 0.1 && maximumStep < 0.06,
                    "Discontinuity in live pitch sweep, largest sample step \(maximumStep)")
        print(String(format: "PASS manual microphone input, 8 live pitch changes, maximum step %.5f", maximumStep))
    }

    /// Drive the live Voice Changer from a 440 Hz tone, including a pitch change
    /// while recording and a monitor mute while the octave shift stays active.
    static func testLiveVoice(rate: Double, channels: UInt32, initialPitch: Float, destination: URL) async throws {
        let signal = buffer(rate: rate, seconds: 3, channels: channels)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let steps = [
            MicTuning(pitch: initialPitch, listen: true, volume: 100),
            MicTuning(pitch: 12, listen: true, volume: 25),
            MicTuning(pitch: 12, listen: false, volume: 25),
            MicTuning(pitch: initialPitch, listen: true, volume: 75)
        ]
        let live = MicLiveEngine()
        try await live.start(engine: engine, source: player, format: signal.format, voice: true,
                             tuning: steps[0], destination: destination) { _ in }
        func play() {
            player.scheduleBuffer(signal, at: nil)
            player.play()
        }
        play()
        defer { player.stop(); engine.stop() }

        // A player can satisfy variable-rate pulls that a microphone cannot.
        // An offline pitch measurement alone would miss this graph regression.
        let units = engine.attachedNodes.compactMap { ($0 as? AVAudioUnit)?.audioComponentDescription }
        try require(!units.contains { $0.componentType == kAudioUnitType_FormatConverter },
                    "Live voice attached a format converter to the microphone graph")
        try require(units.contains { $0.componentSubType == kAudioUnitSubType_Pitch },
                    "Live voice did not attach the pitch effect")

        // The entire run fits in the capture ring, even if rendering outruns the polling task.
        let frames = 30_000
        let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var monitor = [Float]()
        for (index, tuning) in steps.enumerated() {
            if index > 0 { try await live.apply(tuning) }
            for offset in stride(from: 0, to: frames, by: 512) {
                let count = AVAudioFrameCount(min(512, frames - offset))
                try require(try engine.renderOffline(count, to: block) == .success && block.frameLength == count,
                            "Live voice failed to render at \(rate) Hz, pitch \(tuning.pitch)")
                monitor.append(contentsOf: UnsafeBufferPointer(start: block.floatChannelData![0], count: Int(count)))
            }
        }
        let saved = try await live.stop()
        try require(!engine.isRunning && saved.url == destination && saved.error == nil,
                    "Live voice did not stop cleanly: \(saved.error ?? "missing recording")")
        let recording = try read(destination, frames: Int64(frames * steps.count))
        var verified = [Int]()
        var levels = [Float]()
        for (index, tuning) in steps.enumerated() {
            // Let the pitch processor and mixer settle, then measure half a second.
            let end = (index + 1) * frames
            let window = (end - 24_000)..<end
            let expected = 440 * pow(2, Double(tuning.pitch) / 12)
            let rms = sqrt(recording[window].reduce(Float(0)) { $0 + $1 * $1 } / Float(window.count))
            try require(rms > 0.02, "Live voice recording too quiet at step \(index)")
            // Sidebands can add zero crossings. Require the target tone itself
            // to account for more than half of the recorded signal power.
            let amplitude = magnitude(recording, at: expected, start: window.lowerBound)
            try require(amplitude > Double(rms),
                        "Live voice at \(rate) Hz: \(expected) Hz amplitude \(amplitude), RMS \(rms)")
            let gain = tuning.listen ? tuning.volume / 100 : 0
            try require(window.allSatisfy { abs(monitor[$0] - recording[$0] * gain) < 0.0002 },
                        "Live voice monitor does not match the recording at step \(index)")
            verified.append(Int(expected))
            levels.append(rms)
        }
        try require(abs(levels[2] / levels[1] - 1) < 0.1, "Muting the monitor changed the recorded voice level")
        print("PASS live Voice Changer \(Int(rate)) Hz x \(channels) → 48 kHz mono, \(verified) Hz, monitor 100/25/mute/75%, stop")
    }

    /// Exercise the same actor used by the panel. Only its source and output device
    /// are replaced by an offline signal and a manually rendered monitor buffer.
    static func testLiveControls(destination: URL) async throws {
        let signal = buffer(seconds: 4.8)
        let samples = signal.floatChannelData![0]
        for i in 0..<Int(signal.frameLength) {
            let time = Double(i)
            samples[i] = Float(0.22 * sin(time * (0.008 + time * 0.0000005)))
        }
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: signal.format, maximumFrameCount: 4096)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let readings = MicReadings()
        let live = MicLiveEngine()
        try await live.start(engine: engine, source: player, format: signal.format, voice: false,
                             tuning: .init(listen: true, volume: 25), destination: nil) {
            readings.append($0)
        }
        func startSignal() {
            player.scheduleBuffer(signal, at: nil)
            player.play()
        }
        startSignal()
        defer { player.stop(); engine.stop() }
        let output = AVAudioPCMBuffer(pcmFormat: signal.format, frameCapacity: 4096)!
        func pull(_ frames: Int) throws -> [Float] {
            var stream = [Float]()
            while stream.count < frames {
                let count = AVAudioFrameCount(min(frames - stream.count, 1973))
                try require(try engine.renderOffline(count, to: output) == .success && output.frameLength > 0,
                            "Monitor did not render")
                stream.append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
            }
            return stream
        }
        _ = try pull(13_053)
        try await live.beginTake(at: destination)
        let first = try pull(52_531)
        await live.pause(true)
        let paused = try pull(33_333)
        try require((paused.max() ?? 0) > 0.05, "Paused recording also stopped monitoring")
        await live.pause(false)
        let resumed = try pull(62_139)
        try await live.apply(.init(listen: true, volume: 75))
        let louder = try pull(51_199)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        try require(readings.events.contains { $0.error?.contains("device changed") == true },
                    "Device-change notification was not delivered")
        let saved = try await live.stop()
        try require(saved.url == destination && saved.error == nil, "Take not finalized after device change")
        try require(!engine.isRunning, "Audio engine was left running")
        let stoppedAgain = try await live.stop()
        try require(stoppedAgain.url == nil && stoppedAgain.error == nil, "Duplicate stop repeated a result")
        let recording = try read(destination, frames: 165_869)
        var offset = 0
        for (reference, gain): ([Float], Float) in [(first, 0.25), (resumed, 0.25), (louder, 0.75)] {
            // Ignore the mixer volume ramp, then compare the two paths sample for sample.
            let error = (2048..<reference.count).reduce(Float(0)) {
                max($0, abs(reference[$1] - recording[offset + $1] * gain))
            }
            try require(error < 0.0002, "Misaligned monitor, gain or pause at \(offset), error \(error)")
            offset += reference.count
        }
        print("PASS microphone 48,523 samples including the final 523, narration 165,869 samples after removing preroll and pause, monitor 25% / 75%, device change and stop")
    }
}

private extension MicrophoneTests {
    static func testEffectContent(renderer: MicRenderer, dir: URL) async throws {
        func url(_ id: String) -> URL { dir.appendingPathComponent("signal-\(id).wav") }
        // Three simultaneous calibration frequencies with distinct amplitudes.
        let calibration = buffer()
        for i in 0..<48_000 {
            let time = 2 * Double.pi * Double(i) / 48_000
            let sample = 0.05 * sin(time * 24) + 0.07 * sin(time * 1000) + 0.06 * sin(time * 8000)
            calibration.floatChannelData![0][i] = Float(sample)
        }
        try save(calibration, url("calibration"))
        try await renderer.render(input: url("calibration"), output: url("narration"),
                                  tuning: .init(lowCut: true, level: true), preview: false)
        let narration = try read(url("narration"))
        let low = magnitude(narration, at: 24), mid = magnitude(narration, at: 1000)
        try require(low < 0.012 && (0.09...0.12).contains(mid), "Rumble filter or voice leveling failed")
        try await renderer.render(input: url("calibration"), output: url("bright"),
                                  tuning: .init(brightness: 12), preview: false)
        let bright = try read(url("bright"))
        try require(magnitude(bright, at: 8000) > 0.20 && abs(magnitude(bright, at: 24) - 0.05) < 0.003,
                    "The high shelf did not selectively boost the upper band")

        let quiet = buffer(amplitude: 0.0007)
        try save(quiet, url("quiet"))
        try await renderer.render(input: url("quiet"), output: url("gate"), tuning: .init(gate: true), preview: false)
        let gated = try read(url("gate"))
        try require(gated[24_000...].map(abs).max() ?? 1 < 0.0002, "Noise gate did not suppress the quiet signal")

        let overdrive = buffer()
        for i in 0..<48_000 {
            overdrive.floatChannelData![0][i] = 0.2 * sin(Float(i) * (2 * .pi / 48_000 * 8000))
        }
        try save(overdrive, url("overdrive"))
        try await renderer.render(input: url("overdrive"), output: url("limited"),
                                  tuning: .init(gain: 24), preview: false)
        let limited = try read(url("limited"))
        let rms = sqrt(limited[24_000..<44_000].reduce(Float(0)) { $0 + $1 * $1 } / 20_000)
        try require((0.4...0.85).contains(rms), "Sustained +24 dB boost suppressed the output")
        try require(limited.map(abs).max() ?? 1 < 1, "The limiter exceeded full scale")

        let markers = buffer(seconds: 48_523.0 / 48_000, amplitude: 0)
        markers.floatChannelData![0][0] = 0.4
        markers.floatChannelData![0][48_522] = -0.3
        try save(markers, url("markers"))
        try await renderer.render(input: url("markers"), output: url("dry"), tuning: .init(), preview: false)
        let dry = try read(url("dry"), frames: 48_523)
        try require(abs(dry[0] - 0.4) < 0.0001 && abs(dry[48_522] + 0.3) < 0.0001,
                    "Processing latency shifted or lost an edge marker")
        try await renderer.render(input: url("markers"), output: url("delay"), tuning: .init(echo: 40), preview: false)
        let delay = try read(url("delay"), frames: 57_179)
        try require((delay[8638...8642].max() ?? 0) > 0.15 && (delay.suffix(18).min() ?? 0) < -0.12,
                    "Missing 180 ms echo of the first or the last sample")
        print(String(format: "PASS narration 24 Hz = %.4f, 1 kHz = %.4f, brightness, noise gate, +24 dB RMS %.4f, first and last 180 ms echo", low, mid, rms))
    }
}

private extension MicrophoneTests {
    enum ModelReply: CaseIterable { case complete, truncated, cancel }

    static func testLoopback(renderer: MicRenderer, dir: URL) async throws {
        let signal = buffer(seconds: 6941.0 / 48_000)
        let input = dir.appendingPathComponent("loopback-input.wav")
        try save(signal, input)
        for mode in ModelReply.allCases {
            let output = dir.appendingPathComponent("loopback-\(mode).wav")
            let listener = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            try require(listener >= 0, "Loopback fixture socket creation failed")
            defer { Darwin.close(listener) }
            var address = MicLoopback.endpoint(port: 0)
            try require(address.sin_addr.s_addr.bigEndian == 0x7f00_0001, "Fixture must use loopback")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            try withUnsafeMutablePointer(to: &address) { ptr in
                try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try require(Darwin.bind(listener, $0, size) == 0 && Darwin.listen(listener, 2) == 0 &&
                                getsockname(listener, $0, &size) == 0, "Could not bind an ephemeral loopback port")
                }
            }
            let port = UInt16(bigEndian: address.sin_port)
            let fixture = VoiceFixture(port: port, invert: true)
            let model = try MicAI(port: String(port))
            let client = Task {
                try await renderer.render(input: input, output: output, tuning: .init(), preview: false, model: model)
            }
            do {
                try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        do {
                            for index in 1...2 {
                                try servePacket(listener: listener, port: port, fixture: fixture,
                                                final: index == 2 ? mode : nil, client: client)
                            }
                            done.resume()
                        } catch { done.resume(throwing: error) }
                    }
                }
            } catch {
                client.cancel()
                _ = try? await client.value
                throw error
            }
            do {
                try await client.value
                try require(mode == .complete, "Broken or cancelled stream produced a file")
                let processed = try read(output, frames: 6941)
                let delta = processed.indices.reduce(Float(0)) {
                    max($0, abs(processed[$1] + signal.floatChannelData![0][$1]))
                }
                try require(delta < 0.00015, "Loopback skipped processing or rearranged audio")
            } catch is CancellationError {
                try require(mode == .cancel, "Unexpected cancellation of loopback request")
            } catch let error as QError {
                try require(mode == .truncated && error.message.contains("incomplete"), error.message)
            }
            try require(fixture.count == 2, "Loopback did not receive two ordered PCM packets")
            if mode != .complete {
                try require(!FileManager.default.fileExists(atPath: output.path), "Partial loopback export was left behind")
            }
        }
        print("PASS TCP 127.0.0.1, fragmented response with delayed close, 6,941 inverted samples, interruption and in-flight cancellation")
    }

    static func servePacket(listener: Int32, port: UInt16, fixture: VoiceFixture,
                            final: ModelReply?, client: Task<Void, Error>) throws {
        var ready = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        try require(Darwin.poll(&ready, 1, 3500) == 1, "Missing local voice request")
        let peer = Darwin.accept(listener, nil, nil)
        try require(peer >= 0, "Could not accept loopback request")
        defer { Darwin.close(peer) }
        var flag: Int32 = 1
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        try require(setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout.size(ofValue: flag))) == 0 &&
                    setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
                    "Could not configure loopback test")
        var request = Data()
        var bytes = [UInt8](repeating: 0, count: 2048)
        while request.count < 65536 {
            let count = bytes.withUnsafeMutableBytes { Darwin.recv(peer, $0.baseAddress, $0.count, 0) }
            try require(count > 0, "Incomplete loopback request")
            request.append(contentsOf: bytes.prefix(count))
            if let end = request.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: request[..<end.lowerBound], as: UTF8.self)
                guard let length = header.components(separatedBy: "Content-Length: ").last.flatMap(Int.init)
                else { throw QError("Missing request length") }
                if request.count >= end.upperBound + length { break }
            }
        }
        let reply = try fixture.handle(port, request)
        if final == .cancel {
            client.cancel()
        } else {
            let limit = final == .truncated ? reply.count - 90 : reply.count
            try reply.withUnsafeBytes { bytes in
                var offset = 0
                while offset < limit {
                    let count = Darwin.send(peer, bytes.baseAddress!.advanced(by: offset), min(1279, limit - offset), 0)
                    try require(count > 0, "Interrupted loopback response")
                    offset += count
                }
            }
        }
        // A complete length-delimited reply must finish even before the peer sends EOF.
        if final == .complete || final == .cancel {
            var byte: UInt8 = 0
            try require(Darwin.recv(peer, &byte, 1, 0) == 0, "Client never closed its local connection")
        }
    }
}

private extension MicrophoneTests {
    /// Deliberately stall the consumer beyond the ring capacity. An overflow must
    /// be reported and must not overwrite earlier samples awaiting a disk write.
    static func checkCaptureOverflow(at url: URL) throws {
        let signal = buffer(seconds: 3)
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: signal.format, maximumFrameCount: 4096)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let chain = try MicChain(engine: engine, source: player, sourceFormat: signal.format,
                                 format: signal.format, voice: false, tuning: .init())
        let take = MicTake()
        try take.begin(at: url)
        try chain.observe(take)
        defer { player.stop(); engine.stop(); chain.stopObserving() }
        player.scheduleBuffer(signal, at: nil)
        try engine.start()
        player.play()
        let block = AVAudioPCMBuffer(pcmFormat: signal.format, frameCapacity: 4096)!
        var reference = [Float]()
        for _ in 0..<33 {
            try require(try engine.renderOffline(4096, to: block) == .success, "Overrun fixture did not render")
            reference.append(contentsOf: UnsafeBufferPointer(start: block.floatChannelData![0], count: 4096))
        }
        engine.stop()
        try require(chain.stopObserving()?.error?.contains("buffer") == true, "No warning on capture overrun")
        try require(try take.finish().url == url, "Lost recording after buffer overrun")
        let retained = try read(url, frames: 131_072)
        let error = retained.indices.reduce(Float(0)) { max($0, abs(retained[$1] - reference[$1])) }
        try require(error < 0.0001, "Overrun overwrote the beginning of the take")
        print("PASS capture overrun warns and preserves all 131,072 buffered samples")
    }
}

private extension MicrophoneTests {
    /// The gain slider crosses 0 dB repeatedly. A smooth dual-frequency probe
    /// makes a skipped block, a click or an unplanned delay change measurable.
    static func checkGainSweep() async throws {
        let signal = buffer(seconds: 2.2)
        for i in 0..<Int(signal.frameLength) {
            let time = Double(i) * 2 * Double.pi / 48_000
            signal.floatChannelData![0][i] = Float(0.06 * sin(409 * time) + 0.01 * sin(1733 * time))
        }
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: signal.format, maximumFrameCount: 256)
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let live = MicLiveEngine()
        try await live.start(engine: engine, source: player, format: signal.format, voice: false,
                             tuning: .init(listen: true, volume: 100), destination: nil) { _ in }
        func play() {
            player.scheduleBuffer(signal, at: nil)
            player.play()
        }
        play()
        defer { player.stop(); engine.stop() }
        let out = AVAudioPCMBuffer(pcmFormat: signal.format, frameCapacity: 256)!
        var silence = 0, longest = 0, position = 0
        var last: Float = 0, largest: Float = 0
        let gains: [Float] = [0, -1, 0, 1, 2, 1, 0, -1, 0, 1, 2, 1, 0]
        for gain in gains {
            try await live.apply(.init(gain: gain, listen: true, volume: 100))
            for _ in 0..<30 {
                try require(try engine.renderOffline(256, to: out) == .success, "Gain sweep did not render")
                for i in 0..<Int(out.frameLength) {
                    let sample = out.floatChannelData![0][i]
                    if position > 2048 {
                        silence = abs(sample) < 1e-8 ? silence + 1 : 0
                        longest = max(longest, silence)
                        largest = max(largest, abs(last - sample))
                    }
                    last = sample
                    position += 1
                }
            }
        }
        let stopped = try await live.stop()
        try require(stopped.error == nil && stopped.url == nil, "Unexpected output during monitoring")
        try require(position == 99_840 && longest < 8 && largest < 0.025, "Discontinuity while adjusting input gain")
        print(String(format: "PASS 12 live gain changes, longest digital silence %d frames, largest sample step %.5f", longest, largest))
    }
}
