// Build with Shared.swift and Capture.swift. Pass an existing scratch directory.
// These tests use synthetic pixels and PCM data, with no picker, screen or device.
import AVFoundation
import Foundation
import ScreenCaptureKit

@main enum QCaptureTests {
    static func image(_ level: UInt8) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
        guard status == kCVReturnSuccess, let pixel else { throw QError("Could not allocate a test image.") }
        CVPixelBufferLockBaseAddress(pixel, [])
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        for i in 0..<2 {
            let count = CVPixelBufferGetBytesPerRowOfPlane(pixel, i) * CVPixelBufferGetHeightOfPlane(pixel, i)
            memset(CVPixelBufferGetBaseAddressOfPlane(pixel, i)!, i == 0 ? Int32(level) : 128, count)
        }
        return pixel
    }

    static func brightness(_ image: CGImage) -> Int {
        var pixel = UInt8(0)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel)
    }

    static func payload(_ sample: CMSampleBuffer) throws -> Data {
        guard let block = sample.dataBuffer, block.dataLength > 0 else { throw QError("Missing video packet.") }
        var result = Data(count: block.dataLength)
        let status = result.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard status == noErr else { throw QError("Could not read the encoded test frame.") }
        return result
    }

    // Read the stored MP4 sample count independently of playback edit lists.
    // AVAssetWriter reserves an extended length field for mdat, even on small files.
    static func storedVideoCount(_ data: Data) throws -> Int {
        func number(_ offset: Int) -> Int {
            data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        func boxes(_ name: String, _ range: Range<Int>) throws -> [Range<Int>] {
            var found = [Range<Int>]()
            var offset = range.lowerBound
            while offset + 8 <= range.upperBound {
                var length = number(offset)
                var header = 8
                if length == 1 {
                    guard offset + 16 <= range.upperBound, number(offset + 8) == 0 else {
                        throw QError("Invalid extended fixture box.")
                    }
                    header = 16
                    length = number(offset + 12)
                }
                guard length >= header, offset + length <= range.upperBound else { throw QError("Invalid fixture box.") }
                if data[(offset + 4)..<(offset + 8)] == Data(name.utf8) {
                    found.append((offset + header)..<(offset + length))
                }
                offset += length
            }
            return found
        }
        guard let movie = try boxes("moov", data.indices).first else { throw QError("Missing MP4 metadata.") }
        for track in try boxes("trak", movie) {
            guard let media = try boxes("mdia", track).first, let handler = try boxes("hdlr", media).first,
                  handler.count >= 12, data[handler].dropFirst(8).prefix(4) == Data("vide".utf8),
                  let info = try boxes("minf", media).first, let table = try boxes("stbl", info).first,
                  let sizes = try boxes("stsz", table).first, sizes.count >= 12 else { continue }
            return number(sizes.lowerBound + 8)
        }
        throw QError("Could not read the stored video sample count.")
    }

    static func audio(at time: CMTime, rate: Int, channels: Int, value: Float,
                      splitAt: Int? = nil, then: Float = 0) throws -> CMSampleBuffer {
        let count = rate / 30
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: UInt32(channels))!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count))!
        pcm.frameLength = UInt32(count)
        for channel in 0..<channels {
            pcm.floatChannelData![channel].initialize(repeating: value, count: count)
            if let splitAt {
                for i in splitAt..<count { pcm.floatChannelData![channel][i] = then }
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: format.formatDescription, sampleCount: count,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard status == noErr, let sample,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
                                                              blockBufferMemoryAllocator: nil, flags: 0,
                                                              bufferList: pcm.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { throw QError("Could not make test audio.") }
        return sample
    }

    static func privacy(_ scratch: URL) async throws {
        let file = scratch.appendingPathComponent("Replay \(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }

        let settings = CaptureSettings(audio: .both, history: 5)
        let capture = try CaptureReplay(width: 320, height: 180, settings: settings, progress: { _ in },
                                        failed: { fatalError($0) })
        let empty = try? await capture.snapshot()
        precondition(empty == nil)
        let start = CMTime(value: 2_500_000, timescale: 1)
        let samples = try (0..<10).map { try image(UInt8(20 + $0 * 20)) }
        let privateFrame = try image(232)
        var previousKey: Data?
        // 233 total frames less 150 requested frames places the cut at frame 83.
        let cutoff = start + CMTime(value: 83, timescale: 30)
        for i in 0..<233 {
            let time = start + CMTime(value: Int64(i), timescale: 30)
            let pcm = try audio(at: time, rate: 48_000, channels: 2, value: i < 83 ? -0.5 : 0.1)
            let mic = try audio(at: time, rate: 44_100, channels: 1, value: i < 83 ? -0.5 : 0.3)
            capture.queue.sync { capture.receive(i < 83 ? privateFrame : samples[i / 30], at: time) }
            if i == 0 { _ = try await capture.snapshot() }
            if i == 82 {
                let prior = try await capture.snapshot()
                let key = prior.video.last { $0.sampleAttachments.first?[.notSync] as? Bool != true }!
                previousKey = try payload(key)
            }
            capture.queue.sync {
                capture.receiveAudio(pcm)
                capture.receiveAudio(mic, microphone: true)
            }
        }
        capture.freeze()
        let late = start + CMTime(value: 10, timescale: 1)
        let lateAudio = try audio(at: late, rate: 48_000, channels: 2, value: -0.5)
        capture.queue.sync {
            capture.receive(privateFrame, at: late)
            capture.receiveAudio(lateAudio)
        }
        let clip = try await capture.snapshot()
        precondition(clip.end == start + CMTime(value: 233, timescale: 30))
        await capture.close()
        let afterStop = try? await capture.snapshot()
        precondition(afterStop == nil)
        let expected = (clip.end - clip.start).seconds
        precondition((4...5).contains(expected))
        precondition(clip.start >= cutoff && clip.start == clip.video[0].presentationTimeStamp)
        precondition((clip.video + clip.audio + clip.microphone).allSatisfy { $0.presentationTimeStamp >= clip.start })
        precondition(!clip.audio.isEmpty && !clip.microphone.isEmpty)
        let mix = try clip.soundtrack()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let test = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32)!
        test.frameLength = 32
        try mix[0].copyPCMData(fromRange: 48500..<48532, into: test.mutableAudioBufferList)
        for ch in 0..<2 { precondition(abs(test.floatChannelData![ch][10] - 0.2) < 0.01) }
        precondition((120...150).contains(clip.video.count))
        precondition(clip.video[0].sampleAttachments.first?[.notSync] as? Bool != true)
        try await clip.write(to: file)
        let raw = try Data(contentsOf: file)
        let firstPacket = try payload(clip.video[0])
        let stored = try storedVideoCount(raw)
        precondition(stored == clip.video.count)
        precondition(raw.range(of: firstPacket) != nil && raw.range(of: previousKey!) == nil)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        precondition(video.count == 1 && audio.count == 1)
        precondition(abs(duration.seconds - expected) < 0.05)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let first = try await generator.image(at: .zero)
        let last = try await generator.image(at: duration - CMTime(value: 1, timescale: 10))
        precondition(first.image.width == 320 && last.image.height == 180)
        precondition(brightness(first.image) > 20 && brightness(last.image) > brightness(first.image) + 60)
        let duplicate: Void? = try? await clip.write(to: file)
        let preserved = try Data(contentsOf: file)
        precondition(duplicate == nil && preserved == raw)
        let invalid = CaptureClip(video: clip.video, audio: clip.audio, microphone: clip.microphone,
                                  start: clip.start + CMTime(value: 1, timescale: 30), end: clip.end)
        let invalidURL = scratch.appendingPathComponent("Invalid.mp4")
        let invalidResult: Void? = try? await invalid.write(to: invalidURL)
        precondition(invalidResult == nil && !FileManager.default.fileExists(atPath: invalidURL.path))
        print("Replay passed. \(stored) stored H.264 samples, \(duration.seconds) s, mixed audio, no earlier keyframe.")
    }
}

extension QCaptureTests {
    static func settingsAndPermissions() async throws {
        for audio in CaptureAudio.allCases {
            let options = CaptureSettings(cursor: false, fps: 60, audio: audio)
            var requests = 0
            let granted: Void? = try? await options.authorizeAudio {
                requests += 1
                return false
            }
            precondition(requests == (audio.usesMicrophone ? 1 : 0))
            precondition((granted == nil) == audio.usesMicrophone)
            try await options.authorizeAudio { true }
            for replay in [false, true] {
                let setup = try options.configuration(size: CGSize(width: 1728, height: 1117), density: 2, replay: replay)
                precondition(setup.width == 1920 && setup.height == 1240)
                precondition(!setup.showsCursor && setup.preservesAspectRatio)
                precondition(setup.minimumFrameInterval == CMTime(value: 1, timescale: 60))
                precondition(setup.capturesAudio == audio.usesSystem && setup.captureMicrophone == audio.usesMicrophone)
                precondition(setup.excludesCurrentProcessAudio)
                if replay { precondition(setup.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) }
            }
        }
        let options = CaptureSettings(audio: .both)
        let small = try options.configuration(size: CGSize(width: 301, height: 159), density: 1, replay: false)
        precondition(small.width == 300 && small.height == 158)
        let empty = try? options.configuration(size: .zero, density: 1, replay: false)
        let tiny = try? options.configuration(size: CGSize(width: 1, height: 99), density: 1, replay: true)
        precondition(empty == nil && tiny == nil)
        let canceled = Task {
            try await options.authorizeAudio {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        do {
            try await canceled.value
            throw QError("Cancellation while waiting for permission did not prevent capture.")
        } catch is CancellationError {}
        for (code, expected) in [(SCStreamError.Code.userDeclined, "Screen sharing was denied"),
                                 (.failedToStartMicrophoneCapture, "microphone"), (.failedToStartAudioCapture, "System audio")] {
            let error = NSError(domain: SCStreamErrorDomain, code: code.rawValue)
            precondition(CaptureSettings.message(for: error).contains(expected))
        }
        print("Recording settings passed. Four audio modes, even dimensions, source size limits, simulated denial and cancellation.")
    }

    static func edgeTiming(_ scratch: URL) async throws {
        let start = CMTime(value: 85_617, timescale: 1)
        let old = try image(30), latest = try image(190)
        let capture = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(history: 5),
                                        progress: { _ in }, failed: { fatalError($0) })
        let first = try audio(at: start - CMTime(value: 1, timescale: 100), rate: 48_000, channels: 2,
                              value: -0.5, splitAt: 480, then: 0.25)
        let tail = try audio(at: start + CMTime(value: 98, timescale: 100), rate: 48_000, channels: 2,
                             value: 0.3, splitAt: 960, then: -0.5)
        capture.queue.sync {
            capture.receive(old, at: start)
            capture.receiveAudio(first)
            capture.receive(latest, at: start + CMTime(value: 29, timescale: 30))
            capture.receive(old, at: start + CMTime(value: 28, timescale: 30))
            capture.receiveAudio(tail)
            capture.receiveAudio(first)
        }
        let clip = try await capture.snapshot()
        precondition(clip.audio.count == 2 && clip.audio[0].numSamples == 1120 && clip.audio[1].numSamples == 960)
        precondition(clip.audio[0].presentationTimeStamp == clip.start)
        precondition(clip.audio[1].presentationTimeStamp + clip.audio[1].duration == clip.end)
        let pcm = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!,
                                   frameCapacity: 1)!
        pcm.frameLength = 1
        for (index, frame, expected) in [(0, 0, Float(0.25)), (1, 959, Float(0.3))] {
            try clip.audio[index].copyPCMData(fromRange: frame..<(frame + 1), into: pcm.mutableAudioBufferList)
            for channel in 0..<2 { precondition(abs(pcm.floatChannelData![channel][0] - expected) < 0.001) }
        }
        // Exercise the real idle-frame timer. A late old packet must not replace the new picture.
        try await Task.sleep(for: .milliseconds(850))
        let idle = try await capture.snapshot()
        await capture.close()
        precondition((idle.end - clip.end).seconds > 0.2)
        let file = scratch.appendingPathComponent("Static.mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await idle.write(to: file)
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let last = try await generator.image(at: duration - CMTime(value: 1, timescale: 50))
        let level = brightness(last.image)
        precondition(level >= 160)
        print("Replay edges passed. First and last audio blocks trimmed to 1120/960 frames. Idle brightness \(level).")
    }

    static func keyframeDuringMotion() async throws {
        let a = try image(30), b = try image(100), c = try image(190)
        for fps in [30, 60] {
            let capture = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(fps: fps, audio: .none),
                                            progress: { _ in }, failed: { fatalError($0) })
            let before = CMTime(value: 745, timescale: 1000)
            let next = before + CMTime(value: 1, timescale: CMTimeScale(fps))
            capture.queue.sync {
                capture.receive(a, at: .zero)
                capture.receive(b, at: before)
                // This timer tick falls just past the 750 ms keyframe deadline
                // but only ten milliseconds after the current real frame.
                capture.advanceIdle(to: CMTime(value: 755, timescale: 1000))
                capture.receive(c, at: next)
                capture.freeze()
            }
            let clip = try await capture.snapshot()
            await capture.close()
            precondition(clip.video.map(\.presentationTimeStamp) == [.zero, before, next])
            precondition(clip.video.last?.sampleAttachments.first?[.notSync] as? Bool != true)
        }
        print("Motion passed at 30 and 60 fps. A keyframe deadline no longer injects an extra idle picture.")
    }

    // Decode the stored AAC and find the transitions independently of the input PCM.
    static func checkSignals(_ url: URL, length: Double, secondPulse: Bool, holdBright: Bool = false) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        precondition(abs(duration.seconds - length) < 0.04)
        let video = try await asset.loadTracks(withMediaType: .video)
        let sound = try await asset.loadTracks(withMediaType: .audio)
        precondition(video.count == 1 && sound.count == 1)
        let videoTime = try await video[0].load(.timeRange)
        let audioTime = try await sound[0].load(.timeRange)
        precondition(abs(videoTime.start.seconds) < 0.04 && abs(audioTime.start.seconds) < 0.05)
        precondition(abs(videoTime.end.seconds - audioTime.end.seconds) < 0.05)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let dark = try await generator.image(at: CMTime(value: 4, timescale: 10))
        let bright = try await generator.image(at: CMTime(value: 8, timescale: 10))
        let darkAgain = try await generator.image(at: CMTime(value: 13, timescale: 10))
        precondition(brightness(dark.image) < 60 && brightness(bright.image) > 160)
        precondition(holdBright ? brightness(darkAgain.image) > 160 : brightness(darkAgain.image) < 60)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: sound[0], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: true
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? QError("Could not decode audio.") }
        var high = [Double](), low = [Double]()
        while let sample = output.copyNextSampleBuffer() {
            guard let description = sample.formatDescription else { throw QError("Missing decoded audio description.") }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(sample.numSamples))!
            pcm.frameLength = pcm.frameCapacity
            try sample.copyPCMData(fromRange: 0..<sample.numSamples, into: pcm.mutableAudioBufferList)
            for index in stride(from: 0, to: sample.numSamples, by: 24) {
                let value = pcm.floatChannelData![0][index]
                let time = sample.presentationTimeStamp.seconds + Double(index) / format.sampleRate
                if value > 0.12 { high.append(time) }
                if value < -0.12 { low.append(time) }
            }
        }
        precondition(reader.status == .completed)
        guard let begin = high.first, let end = high.last else { throw QError("Missing first audio signal.") }
        precondition(abs(begin - 0.6) < 0.04 && abs(end - 1.2) < 0.04)
        if secondPulse {
            guard let start = low.first, let stop = low.last else { throw QError("Missing second audio signal.") }
            precondition(abs(start - 1.8) < 0.04 && abs(stop - 2.4) < 0.04)
            print(String(format: "Decoded AAC markers %.3f…%.3f and %.3f…%.3f s.", begin, end, start, stop))
        } else {
            precondition(low.isEmpty)
        }
    }
}

extension QCaptureTests {
    @MainActor static func staticEnd(_ original: CaptureClip, scratch: URL) async throws {
        let destination = scratch.appendingPathComponent("Still.mp4")
        for audio in [false, true] {
            let count = audio ? 24 : 2
            let requested = CMTime(value: audio ? 1500 : 2200, timescale: 1000)
            let truncated = CaptureClip(video: Array(original.video.prefix(count)),
                                        audio: audio ? original.audio : [], microphone: audio ? original.microphone : [],
                                        start: original.start, end: audio ? original.end : original.start + CMTime(value: 2, timescale: 30))
            let recording = CaptureRecording(destination: destination)
            recording.markStarted(at: original.start)
            try await truncated.write(to: recording.configuration.outputURL)
            recording.markStopped(at: original.start + requested)
            recording.complete(error: nil)
            guard let file = try await recording.finalize(started: true) else { throw QError("Static recording failed.") }
            precondition(recording.warning == nil)
            let asset = AVURLAsset(url: file)
            let duration = try await asset.load(.duration)
            let video = try await asset.loadTracks(withMediaType: .video)
            guard let cursor = video.first?.makeSampleCursor(presentationTimeStamp: duration) else {
                throw QError("Missing video sample.")
            }
            // A container duration or time range alone can mask a truncated sample table.
            let packetEnd = cursor.presentationTimeStamp + cursor.currentSampleDuration
            precondition(abs(packetEnd.seconds - requested.seconds) < 0.02)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
            let raw = try Data(contentsOf: file)
            let packets = try storedVideoCount(raw)
            let last = try payload(truncated.video.last!)
            precondition(packets == count && raw.range(of: last) != nil)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let final = try await generator.image(at: requested - CMTime(value: 1, timescale: 20))
            precondition(audio ? brightness(final.image) > 160 : brightness(final.image) < 60)
            if audio { try await checkSignals(file, length: 1.5, secondPulse: false, holdBright: true) }
            try FileManager.default.removeItem(at: file)
            print("Static recording passed. \(packets) original H.264 frames reach \(packetEnd.seconds) s. Audio \(audio).")
        }
    }

    @MainActor static func recordingLifecycle(_ clips: [CaptureClip], scratch: URL) async throws {
        let fm = FileManager.default
        let destination = scratch.appendingPathComponent("Recording.mp4")
        var protectedData: Data?
        for (index, clip) in clips.enumerated() {
            let recording = CaptureRecording(destination: destination)
            let config = recording.configuration
            precondition(config.outputFileType == .mp4 && config.videoCodecType == .h264)
            precondition(config.outputURL != destination && config.outputURL.lastPathComponent.hasPrefix("."))
            // Feed a real H.264/AAC MP4 to the same staging URL used by the OS recorder.
            // Substitute only the OS delegate event ordering and the screen input.
            try await clip.write(to: config.outputURL)
            precondition(fm.fileExists(atPath: config.outputURL.path))
            if index == 0 {
                precondition(!fm.fileExists(atPath: destination.path))
                recording.complete(error: nil)
                recording.complete(error: QError("Late callback"))
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(20))
                    recording.complete(error: nil)
                }
            }
            guard let file = try await recording.finalize(started: true, timeout: .seconds(2)) else {
                throw QError("Expected a finished recording.")
            }
            precondition(!fm.fileExists(atPath: config.outputURL.path))
            precondition(recording.finished && fm.fileExists(atPath: file.path))
            try await checkSignals(file, length: index == 0 ? 1.5 : 3, secondPulse: index > 0)
            if let protectedData {
                let preserved = try Data(contentsOf: destination)
                precondition(file != destination && preserved == protectedData)
                try fm.removeItem(at: file)
            } else {
                precondition(file == destination)
                protectedData = try Data(contentsOf: destination)
            }
        }
        try fm.removeItem(at: destination)
        let interrupted = CaptureRecording(destination: destination)
        try await clips[0].write(to: interrupted.configuration.outputURL)
        guard let recovered = try await interrupted.finalize(started: true, timeout: .milliseconds(30)) else {
            throw QError("A valid movie with a missing callback was lost.")
        }
        precondition(interrupted.warning != nil && recovered != destination)
        try await checkSignals(recovered, length: 1.5, secondPulse: false)
        try fm.removeItem(at: recovered)
        for scenario in ["cancelled", "denied", "damaged", "timeout"] {
            let file = CaptureRecording(destination: destination)
            try Data("unfinished".utf8).write(to: file.configuration.outputURL)
            switch scenario {
            case "denied":
                file.complete(error: NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue))
            case "damaged":
                file.complete(error: nil)
            default: break
            }
            do {
                let published = try await file.finalize(started: scenario != "cancelled", timeout: .milliseconds(30))
                precondition(scenario == "cancelled" && published == nil)
            } catch {
                precondition(scenario != "cancelled")
                if scenario == "denied" { precondition(CaptureSettings.message(for: error).contains("denied")) }
                if scenario == "timeout" { precondition(error.localizedDescription.contains("confirm")) }
            }
            precondition(!fm.fileExists(atPath: destination.path) && !fm.fileExists(atPath: file.configuration.outputURL.path))
        }
        print("Recording passed. Two MP4 commits, early and delayed completion, collision protection, valid timeout recovery, cancellation, denial and corruption cleanup.")
    }

    static func repeatedSaves(_ scratch: URL) async throws {
        let fm = FileManager.default
        let dark = try image(30), bright = try image(190)
        let base = CMTime(value: 392_501, timescale: 1)
        let first = scratch.appendingPathComponent("Replay A.mp4")
        let second = scratch.appendingPathComponent("Replay B.mp4")
        let settings = CaptureSettings(audio: .both, history: 5)
        let capture = try CaptureReplay(width: 320, height: 180, settings: settings,
                                        progress: { _ in }, failed: { fatalError($0) })
        func feed(_ source: CaptureReplay, frames: Range<Int>, mono: Bool = false) throws {
            for i in frames {
                let time = base + CMTime(value: Int64(i), timescale: 30)
                let high = (18..<36).contains(i)
                let low = (54..<72).contains(i)
                let system = try audio(at: time, rate: 48_000, channels: 2, value: high ? 0.5 : 0)
                let mic = try audio(at: time, rate: 44_100, channels: 1, value: mono ? (high ? 0.5 : 0) : (low ? -0.5 : 0))
                source.queue.sync {
                    source.receive(high ? bright : dark, at: time)
                    source.receiveAudio(system)
                    source.receiveAudio(mic, microphone: true)
                }
            }
        }
        try feed(capture, frames: 0..<45)
        let short = try await capture.snapshot()
        async let outputA: Void = short.write(to: first)
        try feed(capture, frames: 45..<90)
        let long = try await capture.snapshot()
        capture.freeze()
        await capture.close()
        async let outputB: Void = long.write(to: second)
        _ = try await (outputA, outputB)
        try await checkSignals(first, length: 1.5, secondPulse: false)
        try await checkSignals(second, length: 3, secondPulse: true)
        try fm.removeItem(at: first)
        try fm.removeItem(at: second)
        try await staticEnd(short, scratch: scratch)
        try await recordingLifecycle([short, long], scratch: scratch)

        // Recreate the encoder after a stop and deliberately send unwanted sources.
        for mode in [CaptureAudio.none, .microphone] {
            let next = try CaptureReplay(width: 320, height: 180, settings: CaptureSettings(audio: mode, history: 5),
                                         progress: { _ in }, failed: { fatalError($0) })
            let blank = try? await next.snapshot()
            precondition(blank == nil)
            try feed(next, frames: 0..<45, mono: true)
            let clip = try await next.snapshot()
            await next.close()
            precondition(clip.audio.isEmpty && (clip.microphone.isEmpty == (mode == .none)))
            try await clip.write(to: first)
            if mode == .none {
                let tracks = try await AVURLAsset(url: first).loadTracks(withMediaType: .audio)
                precondition(tracks.isEmpty)
            } else {
                try await checkSignals(first, length: 1.5, secondPulse: false)
            }
            try fm.removeItem(at: first)
        }
        print("Repeated replay passed. Overlapping 1.5 s and 3 s exports, fresh silent and mono sessions, unsolicited audio excluded.")
    }

    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw QError("Pass a scratch directory.") }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let scratch = root.appendingPathComponent("Capture-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        try await settingsAndPermissions()
        try await repeatedSaves(scratch)
        try await keyframeDuringMotion()
        try await edgeTiming(scratch)
        try await privacy(scratch)
        let leftovers = try fm.contentsOfDirectory(atPath: scratch.path)
        precondition(leftovers.isEmpty, "Unfinished files left in capture directory: \(leftovers)")
    }
}
