import Foundation

// From the repo root, compile with Shared.swift and Media.swift. --engine exercises a
// quant-mac-engine in the test executable's tools directory, --models adds Spleeter.
@main
enum MediaTests {
    static func main() async throws {
        let engine = CommandLine.arguments.contains("--engine")
        let models = CommandLine.arguments.contains("--models")
        let catalog = try MediaPreset.load(from: URL(fileURLWithPath: "ui/en.json"))
        let defaults = [
            "mega": "mp4:normal", "frame": "0", "gif": "5", "mute": "", "compress": "28",
            "speed": "fast", "fps": "30", "vsize": "720", "turn": "right", "vcrop": "tall",
            "repeat": "2", "mp4": "", "fit": "10", "reframe": "auto", "volume": "150",
            "extract": "mp3", "normalize": "16", "denoise": "12", "mono": "mix",
            "tempo": "fast", "bass": "3", "fade": "2", "silence": "40", "voicesplit": "two"
        ]
        func preset(_ id: String) -> MediaPreset {
            guard let found = catalog.first(where: { $0.id == id }) else { fatalError("Unknown ID \(id)") }
            return found
        }
        for (id, value) in defaults {
            let tool = preset(id)
            if id != "mega" { precondition((tool.opt ?? "") == value) }
            precondition(tool.validated(value) != nil && tool.validated("1.2,/tmp") == nil, id)
            precondition(Set(tool.keys) == Set(tool.options?.keys.map { $0 } ?? []), id)
            for key in tool.keys { precondition(tool.validated(key) == key, "\(id) \(key)") }
        }
        precondition(preset("frame").validated("0,25") == "0.25")
        for text in ["NaN", "inf", "-1", "86401", "0.001"] { precondition(preset("frame").validated(text) == nil) }
        for text in ["0", "2.5", "401"] { precondition(preset("volume").validated(text) == nil) }
        for text in ["0", "4097"] { precondition(preset("fit").validated(text) == nil) }
        precondition(preset("mega").validated("mp4:high:extra") == nil)
        precondition(Set(MediaFormats.all).count == 34)
        for ext in MediaFormats.all {
            for quality in ["normal", "small", "high"] {
                precondition(preset("mega").validated("\(ext):\(quality)") != nil)
            }
        }
        let fm = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let dir = (scratch ?? fm.temporaryDirectory).appendingPathComponent("quant-media-tests-\(UUID())")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("Ünicode & 'spaces' [1].mp4")
        let audio = dir.appendingPathComponent("track.FLAC")
        let photo = dir.appendingPathComponent("frame.jpg")
        precondition(MediaFormats.choices(for: [source, audio]) == MediaFormats.audio)
        precondition(MediaFormats.choices(for: [photo, audio]).isEmpty)
        precondition(MediaFormats.choices(for: [photo]) == MediaFormats.image)
        precondition(MediaFormats.choices(for: [source]) == MediaFormats.all)
        _ = try await Q.run("ffmpeg", [
            "-v", "error", "-nostdin", "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=24:duration=1.5",
            "-f", "lavfi", "-i", "anoisesrc=color=pink:duration=1.5:seed=9", "-ac", "2",
            "-c:v", "libx264", "-c:a", "aac", source.path
        ])
        let original = try Data(contentsOf: source)
        let input = try await MediaInfo.probe(source)
        precondition(input.video?.width == 160 && input.audio?.channels == 2 && !input.summary.isEmpty)
        precondition(input.lastSeekTime == 1.49)
        func job(_ id: String, _ option: String) -> MediaJob {
            MediaJob(tool: preset(id), source: source, value: option, output: dir)
        }
        let preview = try await job("frame", "0,25").preview!.image()
        precondition(preview.starts(with: [0xff, 0xd8]))
        let crop = try await job("vcrop", "tall").preview!.image()
        precondition(crop.starts(with: [0xff, 0xd8]))

        // A phone can store landscape pixels with a portrait display matrix.
        // The size in the picker should match the upright exported frame.
        let portrait = dir.appendingPathComponent("Quarter turn.mov")
        _ = try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-display_rotation:v:0", "90",
                                         "-i", source.path, "-map", "0:v:0", "-map", "0:a:0", "-c", "copy", portrait.path])
        let portraitInfo = try await MediaInfo.probe(portrait)
        precondition(portraitInfo.video?.width == 160 && portraitInfo.summary.contains("96 × 160"))
        let portraitJob = MediaJob(tool: preset("frame"), source: portrait, value: "0", output: dir)
        let upright = try await portraitJob.export(usingEngine: engine)
        let frameInfo = try await MediaInfo.probe(upright[0])
        precondition(frameInfo.video?.width == 96 && frameInfo.video?.height == 160)
        let muteJob = MediaJob(tool: preset("mute"), source: portrait, value: "", output: dir)
        let silent = try await muteJob.export(usingEngine: engine)
        let silentInfo = try await MediaInfo.probe(silent[0])
        precondition(portraitInfo.audio != nil && silentInfo.audio == nil && silentInfo.summary.contains("96 × 160"))
        func videoHash(_ file: URL) async throws -> String {
            try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-i", file.path, "-map", "0:V:0",
                                        "-c:v", "copy", "-f", "hash", "-hash", "sha256", "-"])
        }
        let originalVideo = try await videoHash(portrait)
        let mutedVideo = try await videoHash(silent[0])
        precondition(!originalVideo.isEmpty && mutedVideo == originalVideo, "Compatible video was re-encoded")

        var cases = defaults.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        cases += [("frame", "0,25"), ("frame", String(input.lastSeekTime!)),
                  ("extract", "flac"), ("extract", "wav"), ("mono", "right"),
                  ("reframe", "center"), ("voicesplit", "stereo"), ("mega", "mp3:small"), ("mega", "jpg:high")]
        if models {
            precondition(engine)
            _ = try await Q.run("quant-mac-engine", ["--check", "voicesplit"])
            cases.append(("voicesplit", "three"))
        }
        var outputs = Set<URL>()
        for (id, option) in cases {
            if !engine && MediaJob.needsEngine(for: id, option: option) { continue }
            if id == "voicesplit" && option != "stereo" && !models { continue }
            let files = try await job(id, option).export(usingEngine: engine)
            precondition(files.count == (id == "voicesplit" ? (option == "three" ? 3 : 2) : 1))
            for output in files {
                precondition(outputs.insert(output).inserted, "Overwrote \(output)")
                let info = try await MediaInfo.probe(output)
                switch id {
                case "frame": precondition(info.video?.codec_name == "png")
                case "gif": precondition(info.video?.codec_name == "gif")
                case "mute": precondition(info.audio == nil && info.video?.codec_name == "h264")
                case "mp4", "compress": precondition(info.video?.codec_name == "h264" && info.audio?.codec_name == "aac")
                case "mega": precondition(output.pathExtension == String(option.prefix { $0 != ":" }))
                case "reframe": precondition(info.video?.width == 1080 && info.video?.height == 1920)
                case "fit": precondition((Int(info.format?.size ?? "") ?? .max) <= 10_000_000)
                case "turn": precondition(info.video?.width == 96 && info.video?.height == 160)
                case "vcrop": precondition(info.video?.width == 54 && info.video?.height == 96)
                case "vsize": precondition(info.video?.height == 720)
                case "repeat": precondition(abs((info.duration ?? 0) - 3) < 0.2)
                case "speed", "tempo": precondition(abs((info.duration ?? 0) - 1) < 0.2)
                case "mono": precondition(info.audio?.channels == 1)
                case "voicesplit": precondition(info.audio?.codec_name == "flac")
                case "extract": precondition(info.audio?.codec_name == (option == "wav" ? "pcm_s16le" : option))
                case "fps":
                    let fps = try await Q.run("ffprobe", ["-v", "error", "-select_streams", "v:0", "-show_entries",
                        "stream=r_frame_rate", "-of", "csv=p=0", output.path])
                    precondition(fps == "30/1")
                default: precondition(info.audio?.codec_name == "mp3" && info.video == nil)
                }
            }
        }
        do {
            _ = try await job("frame", "10").export(usingEngine: engine)
            fatalError("Out-of-range frame published")
        } catch { /* Expected */ }
        let after = try Data(contentsOf: source)
        precondition(after == original)
        print("Media passed (\(defaults.count) presets, \(outputs.count) exports, \(engine ? "QUANT engine" : "direct FFmpeg")).")
        do {
            try await MediaContentTests(dir: dir, engine: engine, presets: catalog).run()
        } catch {
            print("Media content check failed. \(error.localizedDescription)")
            exit(1)
        }
    }
}

// Inspect decoded pixels and samples independently of the export command. All media is
// generated locally from test colors, seeded noise and silence. No device input is used.
private struct MediaContentTests {
    let dir: URL
    let engine: Bool
    let presets: [MediaPreset]
    var card: URL { dir.appendingPathComponent("Color card 24 fps.mkv") }
    var output: URL { dir.appendingPathComponent("Content checks") }
    var subtitles: URL { dir.appendingPathComponent("Grüße.srt") }

    func run() async throws {
        try await makeCard()
        try await video()
        try await variableRate()
        try await sound()
        try await pauses()
        try await dialogue()
        try await batch()
        try await cancellation()
    }

    func require(_ success: Bool, _ why: String) throws {
        if !success { throw QError(why) }
    }

    @discardableResult func ff(_ args: [String]) async throws -> String {
        try await Q.run("ffmpeg", ["-v", "error", "-nostdin", "-n"] + args)
    }

    func job(_ id: String, _ option: String, _ source: URL? = nil, to folder: URL? = nil) -> MediaJob {
        MediaJob(tool: presets.first { $0.id == id }!, source: source ?? card, value: option, output: folder ?? output)
    }

    func export(_ id: String, _ option: String, _ source: URL? = nil) async throws -> URL {
        let files = try await job(id, option, source).export(usingEngine: engine)
        try require(files.count == 1, "\(id) expected a single export")
        return files[0]
    }

    func expectFailure(_ task: MediaJob, containing message: String? = nil) async throws {
        do { _ = try await task.export(usingEngine: engine) }
        catch {
            if let message {
                try require(error.localizedDescription.localizedCaseInsensitiveContains(message),
                            "Unexpected \(task.tool.id) failure. \(error.localizedDescription)")
            }
            return
        }
        throw QError("\(task.tool.id) unexpectedly succeeded on \(task.source.lastPathComponent)")
    }

    // The card has four colored quadrants, magenta sides, a center marker that flips from
    // yellow to cyan after 2 seconds and a noisy strip to exercise video compression.
    // The first audio track has low-frequency noise on the left and narrow-band noise
    // around 1,700 Hz on the right. The second track is silent.
    func makeCard() async throws {
        let pixels = [
            "testsrc2=s=160x96:r=24:d=4", "noise=alls=80:allf=t:all_seed=15",
            "drawbox=x=0:y=0:w=160:h=82:color=magenta:t=fill",
            "drawbox=x=20:y=0:w=60:h=48:color=red:t=fill", "drawbox=x=80:y=0:w=60:h=48:color=lime:t=fill",
            "drawbox=x=20:y=48:w=60:h=34:color=blue:t=fill", "drawbox=x=80:y=48:w=60:h=34:color=white:t=fill",
            "drawbox=x=60:y=32:w=40:h=32:color=yellow:t=fill",
            "drawbox=x=60:y=32:w=40:h=32:color=cyan:t=fill:enable='gte(t,2)'"
        ].joined(separator: ",")
        let noise = "anoisesrc=color=white:sample_rate=48000:duration=4"
        let band = "bandpass=f=1700:width_type=h:w=120"
        try await ff([
            "-f", "lavfi", "-i", pixels,
            "-f", "lavfi", "-i", "\(noise):seed=714:amplitude=0.25,lowpass=f=58,lowpass=f=58,volume=3",
            "-f", "lavfi", "-i", "\(noise):seed=836:amplitude=0.20,\(band),\(band)",
            "-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=48000:duration=4",
            "-filter_complex", "[1:a][2:a]amerge=inputs=2[stereo]", "-map", "0:v", "-map", "[stereo]", "-map", "3:a",
            "-c:v", "ffv1", "-c:a", "pcm_s16le", card.path
        ])
        try "1\n00:00:00,125 --> 00:00:01,875\nGrüße 24\n".write(to: subtitles, atomically: true, encoding: .utf8)
    }

    func decode(_ file: URL, _ options: [String]) async throws -> Data {
        let raw = dir.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: raw) }
        try await ff(["-i", file.path] + options + [raw.path])
        return try Data(contentsOf: raw)
    }

    struct Pixels {
        let bytes: Data
        let stride = 16 * 10 * 3
        var frames: Int { bytes.count / stride }

        func near(_ rgb: Int, at index: Int, x: Int = 8, y: Int = 5) -> Bool {
            guard index < frames else { return false }
            let first = index * stride + (y * 16 + x) * 3
            return (0...2).allSatisfy { abs(Int(bytes[first + $0]) - ((rgb >> (16 - 8 * $0)) & 255)) < 80 }
        }

        var markerChanges: Bool {
            frames > 1 && near(0xffff00, at: 0) && near(0x00ffff, at: frames - 1)
        }
    }

    func pixels(_ file: URL) async throws -> Pixels {
        let data = try await decode(file, ["-map", "0:V:0", "-vf", "scale=16:10:flags=area", "-fps_mode", "passthrough",
                                           "-pix_fmt", "rgb24", "-f", "rawvideo"])
        try require(!data.isEmpty, "Missing pixels for \(file.lastPathComponent)")
        return Pixels(bytes: data)
    }

    func size(_ file: URL) throws -> Int {
        try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }

    func video() async throws {
        let first = try await pixels(export("frame", "0"))
        let second = try await pixels(export("frame", "2,25"))
        try require(first.near(0xffff00, at: 0) && second.near(0x00ffff, at: 0), "PNG seek did not change frames")
        let gif = try await pixels(export("gif", "3"))
        try require(gif.frames == 36 && gif.markerChanges, "The GIF should contain 36 changing frames")
        let muted = try await export("mute", "")
        let mutedInfo = try await MediaInfo.probe(muted)
        let silent = try await pixels(muted)
        try require(silent.frames == 96 && silent.markerChanges && mutedInfo.audio == nil, "Mute changed video or retained audio")
        try await expectFailure(job("extract", "wav", muted))
        let low = try await export("compress", "23")
        let high = try await export("compress", "33")
        let compressed = try await pixels(high)
        try require(try size(high) < size(low) && compressed.markerChanges, "High compression should reduce bytes and retain content")
        let converted = try await export("mp4", "")
        let mp4 = try await MediaInfo.probe(converted)
        let convertedFrames = try await pixels(converted)
        try require(mp4.video?.codec_name == "h264" && mp4.audio?.codec_name == "aac" &&
                    convertedFrames.markerChanges, "MKV did not become H.264 + AAC")
        let scaled = try await export("vsize", "480")
        let resized = try await MediaInfo.probe(scaled)
        let scaledFrames = try await pixels(scaled)
        try require(resized.video?.width == 800 && resized.video?.height == 480 && scaledFrames.markerChanges,
                    "Aspect ratio or marker lost when resizing")
        let crop = try await export("vcrop", "square")
        let cropInfo = try await MediaInfo.probe(crop)
        let cropped = try await pixels(crop)
        try require(cropInfo.video?.width == 96 && cropInfo.video?.height == 96 && cropped.markerChanges &&
                    first.near(0xff00ff, at: 0, x: 0, y: 2) && cropped.near(0xff0000, at: 0, x: 0, y: 2),
                    "Square crop did not remove the magenta border")
        for (option, topLeft, bottomLeft) in [("left", 0x00ff00, 0xff0000), ("mirror", 0x00ff00, 0xffffff),
                                              ("half", 0xffffff, 0x00ff00), ("right", 0x0000ff, 0xffffff)] {
            let rotated = try await pixels(export("turn", option))
            try require(rotated.near(topLeft, at: 0, x: 4, y: 2) && rotated.near(bottomLeft, at: 0, x: 4, y: 7),
                        "Unexpected \(option) rotation or reflection")
        }
        let fps = try await pixels(export("fps", "50"))
        try require(fps.frames == 200 && fps.near(0xffff00, at: 99) && fps.near(0x00ffff, at: 100), "50 fps timeline changed")
        let loop = try await pixels(export("repeat", "3"))
        try require(loop.frames == 288 && [0, 96, 192].allSatisfy {
            loop.near(0xffff00, at: $0 + 5) && loop.near(0x00ffff, at: $0 + 60)
        }, "Three complete repetitions expected")
        let slowFile = try await export("speed", "half")
        let slow = try await pixels(slowFile)
        let slowInfo = try await MediaInfo.probe(slowFile)
        try require(abs((slowInfo.duration ?? 0) - 8) < 0.1 && slow.near(0xffff00, at: slow.frames / 3) &&
                    slow.near(0x00ffff, at: slow.frames * 2 / 3) && slowInfo.audio != nil, "Slow video or audio timing changed")
        if engine {
            let fit = try await export("fit", "1")
            let fitInfo = try await MediaInfo.probe(fit)
            let fitFrames = try await pixels(fit)
            try require(try size(card) > 1_000_000 && size(fit) <= 1_000_000 && fitFrames.frames == 96 &&
                        fitFrames.markerChanges && fitInfo.audio != nil, "Fit exceeded its byte limit or truncated content")
            print("Fit \(try size(card)) → \(try size(fit)) bytes.")
        }
        print("Video 96 frames, GIF \(gif.frames), 50 fps \(fps.frames), loop \(loop.frames), CRF 23/33 \(try size(low))/\(try size(high)) bytes.")
        try await motion()
    }

    func motion() async throws {
        // A white target moves up and down along the right edge, outside the center crop.
        let file = dir.appendingPathComponent("Moving target.mp4")
        let box = "drawbox=x=250:w=42:h=56:color=white:t=fill"
        let pattern = "color=black:s=320x180:r=8:d=3,\(box):y=16:enable='lt(mod(t,1),0.5)',\(box):y=104:enable='gte(mod(t,1),0.5)'"
        try await ff(["-f", "lavfi", "-i", pattern, "-c:v", "libx264", file.path])
        let fixed = try await pixels(export("reframe", "center", file))
        try require(fixed.frames == 24 && fixed.bytes.allSatisfy { $0 < 16 }, "Center crop moved")
        if engine {
            let tracked = try await pixels(export("reframe", "auto", file))
            try require(tracked.frames == 24 && tracked.bytes.prefix(tracked.stride).allSatisfy { $0 < 16 } &&
                        tracked.bytes.suffix(tracked.stride).contains { $0 > 190 }, "Automatic framing did not follow motion")
        }
    }

    func variableRate() async throws {
        let file = dir.appendingPathComponent("Variable frame rate.mp4")
        try await ff(["-f", "lavfi", "-i", "color=red:s=160x96:r=30:duration=1",
                      "-f", "lavfi", "-i", "color=blue:s=160x96:r=2:duration=2",
                      "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]", "-map", "[v]", "-fps_mode", "vfr",
                      "-c:v", "libx264", "-bf", "0", file.path])
        let input = try await MediaInfo.probe(file)
        try require(input.video?.variableRate == true && input.lastSeekTime == 2.99, "Incorrect VFR seek limit")
        for (time, color) in [("0.99", 0xff0000), ("1.00", 0x0000ff), ("2.99", 0x0000ff)] {
            let command = job("frame", time, file)
            let preview = dir.appendingPathComponent("preview-\(time).jpg")
            let jpeg = try await command.preview!.image()
            try jpeg.write(to: preview)
            let thumb = try await pixels(preview)
            let still = try await pixels(export("frame", time, file))
            try require(thumb.near(color, at: 0) && still.near(color, at: 0), "Wrong held frame at \(time) s")
        }
        try await expectFailure(job("frame", "3", file))
        var conversions = [("mp4", "", 3.0), ("mute", "", 3.0), ("turn", "left", 3.0),
                           ("mega", "mp4:high", 3.0), ("mega", "ts:normal", 3.0), ("mega", "flv:small", 3.0),
                           ("speed", "double", 1.5), ("speed", "half", 6.0), ("reframe", "center", 3.0)]
        if engine { conversions.append(("fit", "1", 3.0)) }
        for (id, option, length) in conversions {
            let converted = try await export(id, option, file)
            let info = try await MediaInfo.probe(converted)
            let frames = try await pixels(converted)
            try require(abs((info.duration ?? 0) - length) < 0.05 && frames.near(0xff0000, at: 0) &&
                        frames.near(0x0000ff, at: frames.frames - 1), "\(id) \(option) lost the final held frame")
        }
        for ext in ["ts", "flv"] {
            let transport = dir.appendingPathComponent("First GOP.\(ext)")
            try await ff(["-i", card.path, "-map", "0:V:0", "-an", "-c:v", "libx264", "-g", "120", transport.path])
            for (time, color) in [("0", 0xffff00), ("0.5", 0xffff00), ("2.75", 0x00ffff)] {
                let still = try await pixels(export("frame", time, transport))
                try require(still.near(color, at: 0), "Seek skipped the first \(ext) group of pictures at \(time)")
            }
        }
        for ext in ["mp4", "mkv"] {
            let delayed = dir.appendingPathComponent("Picture shorter than sound.\(ext)")
            try await ff(["-itsoffset", "1.5", "-f", "lavfi", "-i", "color=blue:s=160x96:r=24:d=1.5",
                          "-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=48000:duration=4",
                          "-c:v", "libx264", "-c:a", ext == "mp4" ? "aac" : "pcm_s16le", delayed.path])
            let probe = try await MediaInfo.probe(delayed)
            try require(probe.lastSeekTime == 2.99, "Incorrect \(ext) end time for a delayed video track")
            let still = try await pixels(export("frame", "2.99", delayed))
            try require(still.near(0x0000ff, at: 0), "Cannot export the last displayed frame of \(ext)")
        }
        print("VFR 30 → 2 fps, exact color at 0.99/1/2.99 s, lengths 3/1.5/6 s.")
    }
}

private extension MediaContentTests {
    func samples(_ file: URL) async throws -> [Float] {
        let data = try await decode(file, ["-map", "0:a:0", "-vn", "-ar", "48000", "-f", "f32le"])
        try require(!data.isEmpty && data.count.isMultiple(of: 4), "No audio samples in \(file.lastPathComponent)")
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    func channel(_ stereo: [Float], _ index: Int) -> [Float] {
        stride(from: index, to: stereo.count, by: 2).map { stereo[$0] }
    }

    func rms(_ values: [Float], _ window: Range<Int>? = nil) -> Double {
        let range = window ?? values.indices
        let energy = values[range].reduce(0.0) { $0 + Double($1) * Double($1) }
        return sqrt(energy / Double(range.count))
    }

    func correlation(_ reference: [Float], _ measured: [Float]) -> Double {
        let count = min(reference.count, measured.count)
        var product = 0.0
        for i in 0..<count { product += Double(reference[i]) * Double(measured[i]) }
        return product / Double(count) / rms(reference, 0..<count) / rms(measured, 0..<count)
    }

    // Narrow-band random noise has a stable zero-crossing rate, even after time stretching.
    func crossingRate(_ samples: [Float]) -> Double {
        var changes = 0
        for i in 1..<samples.count where (samples[i - 1] > 0) != (samples[i] > 0) { changes += 1 }
        return Double(changes) * 24_000 / Double(samples.count)
    }

    func sound() async throws {
        let input = try await samples(card)
        let left = channel(input, 0)
        let right = channel(input, 1)
        try require(input.count == 384_000 && crossingRate(left) < 100 && crossingRate(right) > 1600,
                    "Bad reference channels")
        for ext in ["wav", "flac"] {
            let extracted = try await samples(export("extract", ext))
            try require(extracted == input, "\(ext) was not a lossless extraction of track 1")
        }
        let narrow = dir.appendingPathComponent("Low rate mono.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:sample_rate=8000:duration=2:seed=4:amplitude=0.25",
                      narrow.path])
        let reference = try await samples(narrow)
        try require(reference.count == 96_000, "Bad reference length for 8 kHz mono input")
        for (id, option) in [("volume", "100"), ("extract", "mp3")] {
            let decoded = try await samples(export(id, option, narrow))
            try require(decoded.count == reference.count && correlation(reference, decoded) > 0.95,
                        "\(id) shifted or extended an 8 kHz mono track")
        }
        for (option, reference) in [("left", left), ("right", right), ("mix", zip(left, right).map(+))] {
            let mono = try await samples(export("mono", option))
            try require(mono.count == left.count && correlation(reference, mono) > 0.96, "Wrong mono channel \(option)")
        }
        let reduced = try await samples(export("volume", "25"))
        let boosted = try await samples(export("volume", "200"))
        for (audio, gain) in [(reduced, 0.25), (boosted, 2.0)] {
            try require(abs(rms(audio) / rms(input) - gain) < 0.04 && audio.count == input.count &&
                        correlation(right, channel(audio, 1)) > 0.95, "Volume \(gain) changed timing or level")
        }
        let bass = try await samples(export("bass", "9"))
        let lowGain = rms(channel(bass, 0)) / rms(left)
        let highGain = rms(channel(bass, 1)) / rms(right)
        try require(bass.count == input.count && lowGain > 2.3 && abs(highGain - 1) < 0.1 &&
                    correlation(right, channel(bass, 1)) > 0.95, "Bass filter timing or crossover is wrong")
        let fade = try await samples(export("fade", "1"))
        let start = 0..<9_600, middle = 43_200..<52_800, end = 120_000..<180_000
        try require(fade.count == input.count && rms(fade, start) < 0.12 * rms(input, start) &&
                    abs(rms(fade, middle) / rms(input, middle) - 0.5) < 0.1 &&
                    abs(rms(fade, end) / rms(input, end) - 1) < 0.08, "One-second fade envelope is wrong")
        let tempo = try await samples(export("tempo", "half"))
        let shifted = crossingRate(channel(tempo, 1))
        try require(abs(Double(tempo.count) / 96_000 - 8) < 0.15 && abs(shifted - crossingRate(right)) < 100,
                    "Half-speed audio changed pitch or duration")
        let normalized = try await export("normalize", "19")
        let meter = try await ff(["-i", normalized.path, "-af",
            "ebur128=metadata=1,ametadata=mode=print:key=lavfi.r128.I:file=-", "-f", "null", "-"])
        let lufs = Double(meter.split(separator: "=").last ?? "") ?? .nan
        try require(abs(lufs + 19) < 1, "Integrated level \(lufs) LUFS, expected −19")
        let noise = dir.appendingPathComponent("Steady noise.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:seed=14:sample_rate=48000:amplitude=0.004:duration=4", noise.path])
        let before = try await samples(noise)
        let light = try await samples(export("denoise", "6", noise))
        let strong = try await samples(export("denoise", "20", noise))
        let cleaned = try await samples(export("denoise", "20"))
        try require(rms(strong) < rms(light) * 0.94 && rms(strong) < rms(before) * 0.7 &&
                    cleaned.count == input.count && correlation(right, channel(cleaned, 1)) > 0.9,
                    "Noise suppression failed or shifted the audio")
        print(String(format: "Audio %.2f LUFS, gain %.2f/%.2f, bass %.2f/%.2f, pitch %.0f → %.0f Hz, noise RMS ratio %.2f.",
                     lufs, rms(reduced) / rms(input), rms(boosted) / rms(input), lowGain, highGain,
                     crossingRate(right), shifted, rms(strong) / rms(before)))
    }

    func pauses() async throws {
        let gap = dir.appendingPathComponent("Pauses.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:seed=73:duration=4:sample_rate=48000:amplitude=0.16," +
                      "volume='if(between(t,1,2.4)+between(t,3,3.35),0,1)':eval=frame", gap.path])
        let shortened = try await samples(export("silence", "50", gap))
        let duration = Double(shortened.count) / 48_000
        // The long gap shrinks. The later 350 ms pause is still silent before the final burst.
        try require((3.25...3.60).contains(duration) && rms(shortened, 0..<24_000) > 0.04 &&
                    rms(shortened, 124_800..<129_600) < 0.001 && rms(shortened, 144_000..<153_600) > 0.04,
                    "Shortening pauses lost sound or removed the brief gap")
        let quiet = dir.appendingPathComponent("Silent.wav")
        try await ff(["-f", "lavfi", "-i", "anullsrc=channel_layout=mono:sample_rate=48000:duration=2", quiet.path])
        let failed = dir.appendingPathComponent("No signal")
        try await expectFailure(job("silence", "50", quiet, to: failed), containing: "No audio remains")
        try await expectFailure(job("mono", "right", quiet), containing: "no right channel")
        try await expectFailure(job("voicesplit", "stereo", quiet), containing: "stereo")
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: failed.path)
        try require(!leftovers.contains { $0.hasSuffix(".mp3") || $0.contains(".quant-") },
                    "Shorten pauses published an empty MP3 or left temporary files")
        print(String(format: "Pauses 4 → %.3f s, silent input rejected without output.", duration))
    }

    func dialogue() async throws {
        let centered = dir.appendingPathComponent("Center and sides.wav")
        try await ff(["-f", "lavfi", "-i", "anoisesrc=color=white:seed=700:sample_rate=48000:amplitude=0.15:duration=2," +
                      "pan=stereo|c0=c0|c1=c0", "-c:a", "pcm_s16le", centered.path])
        let original = try await samples(centered)
        let split = try await job("voicesplit", "stereo", centered).export(usingEngine: engine)
        try require(split.count == 2, "Stereo split must save two tracks")
        let dialogue = try await samples(split[0])
        let rest = try await samples(split[1])
        try require(dialogue.count * 2 == original.count && rest.count == original.count &&
                    rms(dialogue) > 0.03 && rms(rest) > 0.001, "Missing or truncated dialogue split")
        var peak = Float.zero
        for i in original.indices {
            peak = max(peak, abs(original[i] - dialogue[i / 2] - rest[i]))
        }
        try require(peak < 0.00001, "Dialogue and background should reconstruct every original sample in sync")
        print(String(format: "Dialogue + background peak error %.8f.", peak))
    }

    @MainActor func batch() async throws {
        let invalid = dir.appendingPathComponent("Bad input.wav")
        try Data("No audio data".utf8).write(to: invalid)
        let commands = [card, invalid, card].map { job("mega", "flac:normal", $0) }
        var started = [Int](), saved = [URL](), failed = [URL: String]()
        await MediaJob.runBatch(commands, usingEngine: engine, onStart: { started.append($0) }) { url, result in
            switch result {
            case .success(let files): saved += files
            case .failure(let error): failed[url] = error.localizedDescription
            }
        }
        try require(started == [1, 2, 3] && failed.count == 1 && failed[invalid]?.contains("damaged") == true &&
                    saved.count == 2 && saved[0] != saved[1],
                    "Batch failed to continue after a bad file or replaced an earlier export")
        let pcm = try await samples(card)
        for file in saved {
            let actual = try await samples(file)
            try require(actual == pcm, "Batch changed the lossless FLAC audio")
        }
        let picture = try await pixels(export("mega", "png:normal"))
        try require(picture.frames == 1 && picture.near(0xffff00, at: 0), "PNG conversion lost the first frame")
        let logo = dir.appendingPathComponent("Transparent.png")
        try await ff(["-f", "lavfi", "-i", "color=black@0:s=320x240,format=rgba," +
                      "drawbox=x=45:y=40:w=200:h=120:t=fill:c=red:replace=1", "-frames:v", "1", "-update", "1", logo.path])
        let jpeg = try await pixels(export("mega", "jpg:normal", logo))
        try require(jpeg.near(0xffffff, at: 0, x: 0, y: 0) && jpeg.near(0xff0000, at: 0),
                    "JPEG should composite transparent areas on white without changing the logo")
        let captions = try await export("mega", "vtt:normal", subtitles)
        let text = try String(contentsOf: captions, encoding: .utf8)
        try require(text.hasPrefix("WEBVTT") && text.contains("00.125 -->") && text.contains("01.875") &&
                    text.contains("Grüße 24"), "Subtitle text or timing changed")
        try await expectFailure(job("mega", "mp4:unknown"))
        try await expectFailure(job("compress", "28", dir.appendingPathComponent("missing.mp4")))
        try await expectFailure(job("mp4", "", invalid))
        try await expectFailure(job("fps", "60", card, to: invalid))
        let unchanged = try String(contentsOf: invalid, encoding: .utf8)
        try require(unchanged == "No audio data", "Invalid destination was overwritten")
        print("Batch FLAC ×2 with malformed input in between, PNG and timed UTF-8 WebVTT passed.")
    }

    @MainActor func cancellation() async throws {
        let fm = FileManager.default
        let folder = dir.appendingPathComponent("Cancelled batch")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let jobs = [job("frame", "0", to: folder), job("vsize", "1440", to: folder), job("frame", "3", to: folder)]
        var started = [Int](), saved = [URL](), failed = 0
        let task = Task { @MainActor in
            await MediaJob.runBatch(jobs, usingEngine: engine, onStart: { started.append($0) }) { _, result in
                switch result {
                case .success(let files): saved += files
                case .failure: failed += 1
                }
            }
        }
        defer { task.cancel() }
        let start = ContinuousClock.now
        var sawStaging = false
        while ContinuousClock.now - start < .seconds(8), failed == 0, saved.count < 2 {
            if started == [1, 2], (try? fm.subpathsOfDirectory(atPath: folder.path).contains { $0.contains(".quant-") }) == true {
                sawStaging = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await task.value
        let paths = try fm.subpathsOfDirectory(atPath: folder.path)
        try require(sawStaging && started == [1, 2] && failed == 0 && saved.count == 1 &&
                    paths.filter { $0.hasSuffix(".png") }.count == 1 &&
                    !paths.contains { $0.contains(".quant-") || $0.hasSuffix(".mp4") },
                    "Cancelling an in-flight batch leaked staged files or started the next item")
        let first = try await pixels(saved[0])
        try require(first.near(0xffff00, at: 0), "Cancelling the second item damaged an earlier export")
        print("Cancelled 1440p export in progress. Prior PNG intact, no partial files or third job.")
    }
}
