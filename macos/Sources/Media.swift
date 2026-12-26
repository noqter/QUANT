import SwiftUI
import UniformTypeIdentifiers

// Keep option values, defaults and numeric limits in sync with the upstream engine.
struct MediaPreset: Decodable {
    let id: String
    let group: String
    let opt: String?
    let action: String?
    let label: String?
    let options: [String: String]?
    let number: [Double]?
    let hint: String?

    static func load(from url: URL) throws -> [MediaPreset] {
        try JSONDecoder().decode([MediaPreset].self, from: Data(contentsOf: url))
    }

    static let catalog = Bundle.main.resourceURL.flatMap {
        try? load(from: $0.appendingPathComponent("ui/en.json"))
    } ?? []

    // JSON dictionaries do not preserve the intended order of the segmented controls.
    var keys: [String] {
        switch id {
        case "extract": return ["mp3", "wav", "flac"]
        case "speed", "tempo": return ["half", "slow", "fast", "double"]
        case "turn": return ["left", "right", "half", "mirror"]
        case "vcrop": return ["square", "wide", "tall", "post"]
        case "mono": return ["mix", "left", "right"]
        case "reframe": return ["auto", "center"]
        case "voicesplit": return ["two", "three"]
        default: return (options?.keys.map { $0 } ?? []).sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
        }
    }

    var controlTitle: String {
        switch id {
        case "speed", "tempo": return "Speed"
        case "fps": return "Frames per second"
        case "vsize": return "Output height"
        case "turn": return "Orientation"
        case "vcrop": return "Aspect ratio"
        case "repeat": return "Total plays"
        case "normalize": return "Target loudness (LUFS)"
        case "denoise": return "Noise reduction"
        case "mono": return "Source channel"
        case "bass": return "Bass gain"
        case "fade": return "Fade duration"
        case "silence": return "Pause removal"
        default: return label ?? "Format"
        }
    }

    // The Rust CLI uses locale-independent decimal points even on a decimal-comma Mac.
    func validated(_ value: String) -> String? {
        if id == "mega" {
            let pair = value.components(separatedBy: ":")
            return pair.count == 2 && MediaFormats.all.contains(pair[0]) &&
                ["normal", "small", "high"].contains(pair[1]) ? value : nil
        }
        if id == "voicesplit" && value == "stereo" { return value }
        if let options { return options[value] != nil && keys.contains(value) ? value : nil }
        guard let number, number.count >= 2 else { return value.isEmpty ? "" : nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard let n = Double(text), n.isFinite, (number[0]...number[1]).contains(n) else { return nil }
        if id == "frame" {
            guard abs(n * 100 - (n * 100).rounded()) < 0.000001 else { return nil }
            return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), n)
        }
        return n == n.rounded() ? String(Int(n)) : nil
    }
}

enum MediaFormats {
    static let video = ["mp4", "mkv", "mov", "webm", "avi", "m4v", "ts", "flv", "ogv", "gif"]
    static let audio = ["mp3", "wav", "flac", "m4a", "aac", "opus", "ogg", "aiff", "wma", "ac3", "caf"]
    static let image = ["png", "jpg", "webp", "bmp", "tiff", "ico", "avif", "tga", "ppm", "pdf"]
    static let subtitle = ["srt", "vtt", "ass"]
    static let all = video + audio + image + subtitle
    static let videoInput = video + ["wmv", "mpg", "mpeg", "mts", "m2ts", "3gp", "vob", "mxf"]
    static let audioInput = audio + ["aif", "mp2", "oga", "amr", "ape", "alac", "mka"]
    static let imageInput = image.filter { $0 != "pdf" } + ["jpeg", "tif", "pgm", "pbm", "jfif", "jpe", "apng"]
    static let subtitleInput = subtitle + ["ssa"]
    static let megaInput = videoInput + audioInput + imageInput + subtitleInput

    static func folder(for ext: String) -> String {
        if audio.contains(ext) { return "Audio" }
        if ext == "pdf" || subtitle.contains(ext) { return "Documents" }
        if image.contains(ext) { return "Images" }
        return "Videos"
    }

    // Show only formats that make sense for every input in the batch.
    static func choices(for sources: [URL]) -> [String] {
        var choices = all
        for source in sources {
            let ext = source.pathExtension.lowercased()
            if videoInput.contains(ext) { continue }
            let allowed = audioInput.contains(ext) ? audio :
                imageInput.contains(ext) ? image : subtitleInput.contains(ext) ? subtitle : []
            choices = choices.filter { allowed.contains($0) }
            if choices.isEmpty { break }
        }
        return choices
    }
}

struct MediaInfo: Decodable {
    struct Stream: Decodable {
        struct Disposition: Decodable { let attached_pic: Int? }
        struct SideData: Decodable { let rotation: Double? }
        let disposition: Disposition?
        let side_data_list: [SideData]?
        let codec_type: String?
        let codec_name, pix_fmt: String?
        let duration, start_time, avg_frame_rate, r_frame_rate: String?
        let tags: [String: String]?
        let channels: Int?
        let width, height: Int?

        // Phone recordings often store a landscape raster and a portrait
        // display matrix. FFmpeg applies that matrix to previews and exports.
        var displaySize: (Int, Int)? {
            guard let width, let height else { return nil }
            let rotation = side_data_list?.compactMap(\.rotation).first ?? Double(tags?["rotate"] ?? "") ?? 0
            let quarterTurn = abs(rotation.truncatingRemainder(dividingBy: 180)) == 90
            return quarterTurn ? (height, width) : (width, height)
        }

        // Restrict stream copy to the playback format used by our normal
        // MP4 exporter. Keep variable-rate clips on the duration-aware path.
        var canCopyToSilentMP4: Bool {
            guard codec_name == "h264", pix_fmt == "yuv420p", let width, let height,
                  width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2),
                  let rate = avg_frame_rate, rate != "0/0", rate == r_frame_rate else { return false }
            return true
        }

        var variableRate: Bool {
            func ratio(_ value: String?) -> Double? {
                let parts = (value ?? "").split(separator: "/")
                guard parts.count == 2, let n = Double(parts[0]), let d = Double(parts[1]),
                      n > 0, d > 0, n.isFinite, d.isFinite else { return nil }
                return n / d
            }
            guard let nominal = ratio(r_frame_rate), let average = ratio(avg_frame_rate) else { return false }
            return abs(average - nominal) > 0.0001
        }
    }
    struct Format: Decodable { let duration, start_time, size: String? }
    let streams: [Stream]
    let format: Format?
    var audio: Stream? { streams.first { $0.codec_type == "audio" } }
    var video: Stream? { streams.first { $0.codec_type == "video" && $0.disposition?.attached_pic != 1 } }
    var duration: Double? {
        guard let n = Double(format?.duration ?? ""), n.isFinite, n > 0 else { return nil }
        return n
    }

    // Sample the frame on screen at the selected instant. Its duration may be very
    // different from the average interval, especially in variable-rate recordings.
    var lastSeekTime: Double? {
        guard let video else { return nil }
        let origin = Double(format?.start_time ?? "") ?? 0
        let end: Double?
        if let length = Double(video.duration ?? ""), length > 0 {
            end = length + (Double(video.start_time ?? "") ?? origin) - origin
        } else if let tag = video.tags?["DURATION"] ?? video.tags?["duration"] {
            // Matroska stores the stream end timestamp here. The container itself
            // can be several seconds longer when the audio outlasts the picture.
            let parts = tag.split(separator: ":").compactMap { Double($0) }
            end = parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] - origin : duration
        } else {
            end = duration
        }
        guard let end, end.isFinite, end > 0 else { return nil }
        return max(0, ceil(end * 100 - 0.000001) - 1) / 100
    }

    var summary: String {
        var parts = [String]()
        if let (w, h) = video?.displaySize { parts.append("\(w) × \(h)") }
        if let codec = audio?.codec_name, let count = audio?.channels {
            parts.append("\(codec.uppercased()) · \(count) ch")
        }
        if let duration { parts.append(duration.formatted(.number.precision(.fractionLength(0...2))) + " s") }
        if let size = Int64(format?.size ?? "") {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: "  ·  ")
    }

    static func probe(_ source: URL) async throws -> Self {
        let result = try await Q.run("ffprobe", [
            "-v", "error", "-protocol_whitelist", "file,pipe", "-show_entries",
            "format=duration,start_time,size:stream=codec_type,codec_name,pix_fmt,channels,width,height,duration," +
                "start_time,avg_frame_rate,r_frame_rate:stream_disposition=attached_pic:" +
                "stream_tags=duration,rotate:stream_side_data=rotation",
            "-of", "json", "-i", source.path
        ])
        return try JSONDecoder().decode(Self.self, from: Data(result.utf8))
    }
}

struct MediaJob {
    let tool: MediaPreset
    let source: URL
    let value: String
    let output: URL

    private static let ffmpeg = ["-nostdin", "-hide_banner", "-loglevel", "error", "-n", "-protocol_whitelist", "file,pipe"]
    private static let speeds = ["half": "0.5", "slow": "0.75", "fast": "1.5", "double": "2"]
    // Keep frames preceding the seek point so a held frame is visible right up to its end.
    // Only the first sample is requested. Preview and PNG export use identical timing.
    private static func frameTiming(_ source: URL, _ seconds: String) -> (seek: [String], filter: String) {
        let time = Double(seconds) ?? 0
        // Transport streams and FLV can seek past the initial group of pictures. Decode
        // a short lead-in there, and never seek when reading the very first frame.
        let lead = ["ts", "mts", "m2ts", "flv"].contains(source.pathExtension.lowercased()) ? min(5, time) : 0
        let seek = time > lead ? ["-noaccurate_seek", "-ss", String(time - lead)] : []
        let trim = lead > 0 ? "setpts=PTS-\(lead)/TB," : ""
        return (seek, trim + "fps=fps=1000:start_time=0:round=up:eof_action=pass")
    }

    private static func geometry(_ id: String, _ option: String) -> String {
        switch id {
        case "turn":
            return ["left": "transpose=cclock", "right": "transpose=clock", "half": "hflip,vflip", "mirror": "hflip"][option] ?? "null"
        case "vcrop", "reframe":
            let (x, y) = ["square": (1, 1), "wide": (16, 9), "tall": (9, 16), "post": (4, 5)][option] ?? (9, 16)
            return "crop='min(iw,ih*\(x)/\(y))':'min(ih,iw*\(y)/\(x))'"
        default: return "null"
        }
    }

    struct Preview: Equatable {
        let source: URL
        let filter: String
        let seek: [String]

        func image() async throws -> Data {
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("quant-preview-\(UUID()).jpg")
            defer { try? FileManager.default.removeItem(at: target) }
            var args = ffmpeg + seek
            args += ["-i", source.path, "-map", "0:V:0", "-frames:v", "1", "-an", "-vf",
                     "\(filter),scale=384:216:force_original_aspect_ratio=decrease", "-q:v", "3", "-update", "1", target.path]
            _ = try await Q.run("ffmpeg", args)
            try Task.checkCancellation()
            return try Data(contentsOf: target)
        }
    }

    var preview: Preview? {
        guard !MediaFormats.audioInput.contains(source.pathExtension.lowercased()),
              !MediaFormats.subtitleInput.contains(source.pathExtension.lowercased()) else { return nil }
        if tool.id == "frame" {
            guard let option = tool.validated(value) else { return nil }
            let timing = Self.frameTiming(source, option)
            return Preview(source: source, filter: timing.filter, seek: timing.seek)
        }
        let transform = tool.id == "reframe" && value == "auto" ? "null" : Self.geometry(tool.id, value)
        return Preview(source: source, filter: transform, seek: [])
    }

    // Snapshot one batch before starting. A bad input must not suppress the remaining files,
    // but cancelling the batch must prevent any subsequent process from being started.
    @MainActor static func runBatch(_ commands: [MediaJob], usingEngine: Bool,
                                    onStart: (Int) -> Void,
                                    finished: (URL, Result<[URL], Error>) -> Void) async {
        for (index, command) in commands.enumerated() {
            if Task.isCancelled { break }
            onStart(index + 1)
            do {
                let files = try await command.export(usingEngine: usingEngine)
                finished(command.source, .success(files))
            } catch {
                if Task.isCancelled { break }
                finished(command.source, .failure(error))
            }
        }
    }

    func export(usingEngine: Bool) async throws -> [URL] {
        try Task.checkCancellation()
        guard source.isFileURL, (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw QError("Choose an existing local file.")
        }
        guard let option = tool.validated(value) else { throw QError("Check the export settings.") }
        if tool.id == "voicesplit", option == "stereo" { return try await stereoSplit() }
        if tool.id == "mute", ["mp4", "mov", "m4v", "mkv"].contains(source.pathExtension.lowercased()),
           let info = try? await MediaInfo.probe(source), info.video?.canCopyToSilentMP4 == true {
            try Task.checkCancellation()
            let args = Self.ffmpeg + ["-abort_on", "empty_output", "-i", source.path, "-map", "0:V:0",
                                      "-an", "-sn", "-dn", "-c:v", "copy", "-map_metadata", "-1",
                                      "-map_chapters", "-1", "-movflags", "+faststart"]
            do {
                return try await render(args, tracks: [("mute", "")], ext: "mp4")
            } catch is QError {
                // A compatible-looking stream may still have unusable timestamps.
                // Let the regular encoder try after the private staging area closes.
                try Task.checkCancellation()
            }
        }
        if tool.id == "mono", option == "right", let info = try? await MediaInfo.probe(source),
           (info.audio?.channels ?? 0) < 2 { throw QError("This file has no right channel. Choose Mix.") }
        try Task.checkCancellation()
        if !usingEngine { return try await directFFmpeg(option) }

        let paths: [String]
        if tool.id == "voicesplit" {
            let result = try await runConverter("quant-mac-engine", [
                "--json", tool.id, source.path, option == "two" ? "2" : "3", output.path
            ])
            paths = try JSONDecoder().decode([String].self, from: Data(result.utf8))
        } else {
            let result = try await runConverter("quant-mac-engine", [tool.id, source.path, option, output.path])
            paths = [result.trimmingCharacters(in: .newlines)]
        }
        let files = paths.map { URL(fileURLWithPath: $0) }
        guard !files.isEmpty, files.allSatisfy(Self.nonempty) else {
            throw QError("The export did not create a readable file.")
        }
        return files
    }

    private static func nonempty(_ file: URL) -> Bool {
        guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return info.isRegularFile == true && (info.fileSize ?? 0) > 0
    }

    private func runConverter(_ executable: String, _ arguments: [String]) async throws -> String {
        do {
            return try await Q.run(executable, arguments)
        } catch {
            let details = error.localizedDescription
            if details.localizedCaseInsensitiveContains("invalid data found when processing input") {
                throw QError("Could not read this file. It may be damaged or use an unsupported format.")
            }
            if details.localizedCaseInsensitiveContains("output file is empty") {
                if tool.id == "silence" { throw QError("No audio remains. Try a lower setting or choose another recording.") }
                if tool.id == "frame" { throw QError("Choose an earlier time in the video.") }
            }
            throw error
        }
    }

    // Stage FFmpeg outputs in a private folder. Publish only finished files without replacing existing exports.
    private func render(_ args: [String], tracks: [(name: String, map: String)], ext: String) async throws -> [URL] {
        let fm = FileManager.default
        let directory = output.appendingPathComponent(MediaFormats.folder(for: ext), isDirectory: true)
        let scratch = directory.appendingPathComponent(".quant-media-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        var arguments = args
        let files = tracks.map { scratch.appendingPathComponent("\($0.name).\(ext)") }
        for (track, file) in zip(tracks, files) {
            if !track.map.isEmpty { arguments += ["-map", track.map, "-c:a", "flac"] }
            arguments.append(file.path)
        }
        _ = try await runConverter("ffmpeg", arguments)
        try Task.checkCancellation()
        guard files.allSatisfy(Self.nonempty) else {
            throw QError(tool.id == "frame" ? "Choose an earlier time in the video." : "FFmpeg produced an empty file.")
        }
        var published = [URL]()
        var stem = source.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 180 { stem.removeLast() }
        for (track, file) in zip(tracks, files) {
            let name = "\(stem.isEmpty ? "QUANT" : stem) - \(track.name)"
            var dest = directory.appendingPathComponent("\(name).\(ext)")
            var suffix = 2
            while fm.fileExists(atPath: dest.path) {
                dest = directory.appendingPathComponent("\(name) (\(suffix)).\(ext)")
                suffix += 1
            }
            try fm.moveItem(at: file, to: dest)
            published.append(dest)
        }
        return published
    }

    private func stereoSplit() async throws -> [URL] {
        if let info = try? await MediaInfo.probe(source), info.audio?.channels != 2 {
            throw QError("The dialogue filter needs a stereo audio track. Use Spleeter for other channel layouts.")
        }
        // FFmpeg emits L, R and a detected dialogue channel. Subtract the estimate from both
        // original channels to retain the stereo residual, including sounds outside the center.
        // Flush the filter's 1,536-sample delay at 48 kHz, then remove its initial padding.
        // Without this, both tracks begin late and lose the final 32 ms of the original.
        let filter = "[0:a:0]aresample=48000,apad=pad_len=1536,dialoguenhance=original=0:enhance=1:voice=2," +
            "atrim=start_sample=1536,asetpts=PTS-STARTPTS,asplit=2[v][r];" +
            "[v]pan=mono|c0=FC[dialogue];[r]pan=stereo|c0=FL-FC|c1=FR-FC[rest]"
        return try await render(Self.ffmpeg + ["-i", source.path, "-filter_complex", filter],
                                tracks: [("Dialogue", "[dialogue]"), ("Background", "[rest]")], ext: "flac")
    }
}

// Standard FFmpeg operations also work in builds without the optional Rust executable.
extension MediaJob {
    static func needsEngine(for id: String, option: String) -> Bool {
        switch id {
        case "fit": return true
        case "reframe": return option == "auto"
        case "voicesplit": return option != "stereo"
        case "mega":
            let ext = String(option.prefix { $0 != ":" })
            return !["mp4", "mov", "m4v", "mkv", "ts", "flv", "mp3", "wav", "flac", "m4a", "aac",
                     "aiff", "caf", "ac3", "opus", "png", "jpg", "srt", "vtt", "ass"].contains(ext)
        default: return false
        }
    }

    private func directFFmpeg(_ option: String) async throws -> [URL] {
        let id = tool.id
        guard !Self.needsEngine(for: id, option: option) else {
            throw QError("This setting requires the QUANT media engine.")
        }
        // FFmpeg can otherwise report success after writing only a container header.
        var args = Self.ffmpeg + ["-abort_on", "empty_output"]
        let timing = id == "frame" ? Self.frameTiming(source, option) : nil
        if let timing { args += timing.seek }
        if id == "repeat", let n = Int(option) { args += ["-stream_loop", String(n - 1)] }
        args += ["-i", source.path]
        let pair = option.components(separatedBy: ":")
        let quality = pair.last == "small" ? 0 : pair.last == "high" ? 2 : 1
        var ext = tool.group == "audio" ? "mp3" : "mp4"
        if id == "extract" || id == "mega" { ext = pair[0] }
        if id == "frame" { ext = "png" }
        if id == "gif" { ext = "gif" }
        let rate = ["96k", "192k", "256k"][quality]
        if MediaFormats.audio.contains(ext) {
            args += ["-map", "0:a:0", "-vn"]
            if let filter = audioFilter(option) { args += ["-af", filter] }
            switch ext {
            case "wav", "caf": args += ["-c:a", "pcm_s16le"]
            case "aiff": args += ["-c:a", "pcm_s16be"]
            case "flac": args += ["-c:a", "flac"]
            // Low-rate MP3 encodes can leave 529 extra decoded samples.
            case "mp3" where id != "mega": args += ["-ar", "48000", "-c:a", "libmp3lame", "-q:a", "2"]
            default:
                let codec = ["m4a": "aac", "mp3": "libmp3lame", "opus": "libopus"][ext] ?? ext
                args += ["-c:a", codec, "-b:a", rate, "-ac", "2", "-ar", "48000"]
            }
        } else if MediaFormats.subtitle.contains(ext) {
            args += ["-map", "0:s:0", "-c:s", ext == "vtt" ? "webvtt" : ext]
        } else if MediaFormats.image.contains(ext) {
            args += ["-map", "0:V:0", "-an", "-frames:v", "1", "-update", "1"]
            if let timing { args += ["-vf", timing.filter] }
            if ext == "jpg" {
                // Composite transparency onto white, matching the engine.
                let white = "format=rgba,split[a][b];[a]lutrgb=r=255:g=255:b=255:a=255[white];[white][b]overlay=format=rgb"
                args += ["-vf", white, "-pix_fmt", "yuvj444p", "-q:v", ["10", "4", "2"][quality]]
            }
        } else if id == "gif" {
            args += ["-map", "0:V:0", "-an", "-t", option, "-vf",
                     "trim=duration=\(option),fps=12,scale='min(iw,640)':-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse",
                     "-loop", "0"]
        } else {
            var vf = Self.geometry(id, option)
            var crf = "19"
            let constantRate = "fps='if(between(source_fps,1,120),source_fps,30)'"
            switch id {
            case "speed":
                guard let speed = Self.speeds[option] else { throw QError("Choose a playback speed.") }
                vf = "setpts=(PTS-STARTPTS)/\(speed),\(constantRate)"
                args += ["-af", "atempo=\(speed)"]
            case "fps": vf = "fps=\(option)"
            case "vsize": vf = "scale=-2:\(option)"
            case "reframe": vf += ",scale=1080:1920:flags=bicubic,setsar=1"
            case "compress": crf = option
            case "mute": crf = "18"
            case "mega": crf = ["28", "21", "16"][quality]
            default: break
            }
            // Reordered frames can lose the final held-frame duration in a VFR
            // recording. Transport streams need regular timestamps instead.
            if ["mp4", "mov", "m4v", "flv", "ts"].contains(ext), id != "speed", id != "fps",
               let info = try? await MediaInfo.probe(source), info.video?.variableRate == true {
                if ext == "ts" { vf = "\(constantRate),\(vf)" }
                else { args += ["-bf", "0"] }
            }
            args += ["-map", "0:V:0", "-vf", vf + ",pad=ceil(iw/2)*2:ceil(ih/2)*2", "-c:v",
                     "libx264", "-pix_fmt", "yuv420p", "-preset", "veryfast", "-crf", crf]
            if id == "mute" { args += ["-an"] }
            else { args += ["-map", "0:a:0?", "-c:a", "aac", "-b:a", id == "compress" ? "128k" : rate] }
            if ["mp4", "m4v", "mov"].contains(ext) { args += ["-movflags", "+faststart"] }
            if ext == "m4v" { args += ["-f", "mp4"] }
        }
        return try await render(args, tracks: [(id, "")], ext: ext)
    }

    private func audioFilter(_ option: String) -> String? {
        switch tool.id {
        case "volume": return "volume=\((Double(option) ?? 100) / 100),alimiter=limit=0.97:level=false:latency=true"
        case "normalize": return "loudnorm=I=-\(option):TP=-1.5:LRA=11"
        case "denoise":
            // Compensate for the noise filter's 25 ms analysis window.
            return "aresample=48000,apad=pad_len=1200,afftdn=nr=\(option):nf=-35:tn=1,atrim=start_sample=1200,asetpts=PTS-STARTPTS"
        case "mono": return ["mix": "aformat=channel_layouts=mono", "left": "pan=mono|c0=c0", "right": "pan=mono|c0=c1"][option]
        case "tempo": return Self.speeds[option].map { "atempo=\($0)" }
        case "bass": return "bass=g=\(option):f=100,alimiter=limit=0.96:level=false:latency=true"
        case "fade": return "afade=t=in:st=0:d=\(option)"
        case "silence":
            return "silenceremove=start_periods=1:start_duration=0.05:start_threshold=-\(option)dB:" +
                "stop_periods=-1:stop_duration=0.7:stop_threshold=-\(option)dB:stop_silence=0.18"
        default: return nil
        }
    }
}

struct MediaPanel: View {
    let id: String

    var body: some View {
        if let tool = MediaPreset.catalog.first(where: { $0.id == id }) {
            MediaEditor(tool: tool).id(tool.id)
        } else {
            Text("QUANT could not load the settings for this tool. Check the app’s ui/en.json resource.")
                .foregroundStyle(.secondary)
        }
    }
}

private struct MediaEditor: View {
    let tool: MediaPreset
    let hasEngine = Q.executable("quant-mac-engine") != nil
    let hasFFmpeg = Q.executable("ffmpeg") != nil

    @State private var sources = [URL]()
    @State private var megaFormats = MediaFormats.all
    @State private var info: MediaInfo?
    @State private var option: String
    @State private var quality = "normal"
    @State private var losslessWebP = false
    @State private var modelChoice: Bool?
    @State private var modelReady = false
    @State private var modelError: String?
    @State private var checks = 0
    @State private var targeted = false
    @State private var importWarning: String?
    @State private var job: Task<Void, Never>?
    @State private var current = 0
    @State private var stopped = false
    @State private var results = [URL]()
    @State private var failures = [URL: String]()

    init(tool: MediaPreset) {
        self.tool = tool
        let initial = tool.id == "mega" ? "mp4" : tool.opt ?? ""
        _option = State(initialValue: tool.id == "reframe" && !hasEngine ? "center" : initial)
    }

    private var useModel: Bool { modelChoice ?? (modelReady || (modelError == nil && hasEngine)) }
    private var value: String {
        if tool.id == "mega" { return "\(option):\(quality)" }
        if tool.id == "voicesplit" && !useModel { return "stereo" }
        return option
    }
    private var inputHint: String {
        if tool.id == "mega" { return "Videos, audio, images or subtitles" }
        return tool.group == "audio" ? "Audio or video files" : "MP4, MOV, MKV, WebM and other videos"
    }
    private var destination: URL {
        let folder: String
        switch tool.id {
        case "mega": folder = MediaFormats.folder(for: option)
        case "frame": folder = "Images"
        default: folder = tool.group == "audio" ? "Audio" : "Videos"
        }
        return Q.outputDirectory.appendingPathComponent(folder, isDirectory: true)
    }
    private var warning: String? {
        if !hasFFmpeg { return "FFmpeg is missing. Check the tools in Settings." }
        if tool.id == "fit" && Q.executable("ffprobe") == nil { return "Fit requires FFprobe. Check the tools in Settings." }
        if tool.id == "mega" && megaFormats.isEmpty {
            return "These files have no common output format. Convert them in separate batches."
        }
        if tool.id == "voicesplit", useModel, let modelError { return modelError }
        if !hasEngine && MediaJob.needsEngine(for: tool.id, option: value) {
            return "This setting requires the QUANT media engine."
        }
        guard let valid = tool.validated(value) else {
            switch tool.id {
            case "frame": return "Enter 0 to 86400 seconds, with up to two decimal places."
            case "volume": return "Enter a whole number from 1 to 400."
            case "fit": return "Enter a whole number from 1 to 4096 MB."
            default: return "Choose an output setting."
            }
        }
        guard sources.count == 1, let info else { return nil }
        if tool.group == "video", tool.id != "mega", info.video == nil {
            return "Choose a file that contains a video track."
        }
        if tool.id == "frame", let end = info.lastSeekTime, let seconds = Double(valid), seconds > end {
            return "Choose a time before the end of the video."
        }
        if tool.group == "audio" && info.audio == nil { return "This file has no audio track." }
        if tool.id == "voicesplit" && !useModel && info.audio?.channels != 2 {
            return "The dialogue filter needs a stereo track. Choose Spleeter for this file."
        }
        if tool.id == "mono", option == "right", (info.audio?.channels ?? 0) < 2 {
            return "This file has no right channel. Choose Mix."
        }
        if tool.id == "mega", MediaFormats.audio.contains(option), info.audio == nil {
            return "Choose a different output format. This file has no audio track."
        }
        if tool.id == "mega", MediaFormats.subtitle.contains(option), !info.streams.contains(where: { $0.codec_type == "subtitle" }) {
            return "Choose a file with a text subtitle track or select a different output format."
        }
        return nil
    }

    private var canStart: Bool {
        !sources.isEmpty && warning == nil && (tool.id != "voicesplit" || !useModel || modelReady)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 14) {
                filePicker
                    .dropDestination(for: URL.self) { urls, _ in
                        guard job == nil else { return false }
                        return add(urls)
                    } isTargeted: { targeted = $0 }
                if let importWarning { notice(importWarning) }
                settings
                if let warning { notice(warning) }
            }
            .disabled(job != nil)
            if job == nil {
                HStack(spacing: 12) {
                    Button(tool.action ?? "Convert") { start() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!canStart)
                    Label((destination.path as NSString).abbreviatingWithTildeInPath, systemImage: "folder")
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(destination.path)
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(stopped ? "Cancelling…" : "Processing \(current) of \(sources.count)")
                        .monospacedDigit()
                    if sources.indices.contains(current - 1) {
                        Text(sources[current - 1].lastPathComponent)
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("Cancel") { stopped = true; job?.cancel() }.disabled(stopped)
                }
            }
            if stopped && job == nil { Text("Cancelled. Completed files are kept.").foregroundStyle(.secondary) }
            if !results.isEmpty || !failures.isEmpty { report }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: sources.first) {
            info = nil
            guard let first = sources.first else { return }
            let details = try? await MediaInfo.probe(first)
            if !Task.isCancelled { info = details }
        }
        .task(id: checks) {
            guard tool.id == "voicesplit" else { return }
            modelError = nil
            do {
                _ = try await Q.run("quant-mac-engine", ["--check", "voicesplit"])
                modelReady = true
            } catch {
                guard !Task.isCancelled else { return }
                modelReady = false
                modelError = error.localizedDescription
            }
        }
        .task(id: option == "webp") {
            guard tool.id == "mega", option == "webp",
                  let encoders = try? await Q.run("ffmpeg", ["-hide_banner", "-encoders"]) else { return }
            losslessWebP = !encoders.split(whereSeparator: \.isWhitespace).contains("libwebp")
        }
        .onDisappear { job?.cancel() }
    }

    private func notice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    @ViewBuilder private var filePicker: some View {
        if let first = sources.first {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        let input = MediaJob(tool: tool, source: first, value: value, output: Q.outputDirectory)
                        MediaThumbnail(request: input.preview)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(first.lastPathComponent).font(.headline).lineLimit(1)
                                .truncationMode(.middle).help(first.path)
                            if let info {
                                Text(info.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                            }
                            if sources.count > 1 {
                                Text("First of \(sources.count) files").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        removeButton(first)
                    }
                    if sources.count > 1 {
                        DisclosureGroup("Other files (\(sources.count - 1))") {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(sources.dropFirst(), id: \.self) { url in
                                    HStack {
                                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                                        Spacer()
                                        removeButton(url)
                                    }
                                }
                            }.padding(.top, 6)
                        }
                    }
                    Divider()
                    HStack(spacing: 10) {
                        Button("Add files…", action: choose)
                        Text("or drop more files here").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear") { updateSelection([]) }
                    }
                }.padding(6)
            }
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.tint.opacity(targeted ? 1 : 0), lineWidth: 2))
        } else {
            Button(action: choose) {
                VStack(spacing: 7) {
                    Image(systemName: "square.and.arrow.down").font(.title).foregroundStyle(.tint)
                    Text("Choose files or drop them here").font(.headline)
                    Text(inputHint).font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 124)
                .background(.tint.opacity(targeted ? 0.13 : 0.035), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(
                    targeted ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(0.45)),
                    style: StrokeStyle(lineWidth: 1.25, dash: [6, 4])))
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }

    private func removeButton(_ url: URL) -> some View {
        Button {
            updateSelection(sources.filter { $0 != url })
        } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
            .buttonStyle(.plain).help("Remove from list")
            .accessibilityLabel("Remove \(url.lastPathComponent) from list")
    }

    private func choose() {
        var types: [UTType] = [.movie, .video]
        var extensions = MediaFormats.videoInput
        if tool.group == "audio" { types.append(.audio); extensions += MediaFormats.audioInput }
        if tool.id == "mega" { extensions = MediaFormats.megaInput }
        types += extensions.compactMap { UTType(filenameExtension: $0) }
        Q.pickFiles(types, multiple: true) { _ = add($0) }
    }

    private func add(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty else { return false }
        var unique = Set(sources)
        var skipped = 0
        var updated = sources
        for url in urls {
            guard url.isFileURL, !url.hasDirectoryPath,
                  tool.id != "mega" || MediaFormats.megaInput.contains(url.pathExtension.lowercased()) else {
                skipped += 1
                continue
            }
            let local = url.standardizedFileURL
            if unique.insert(local).inserted { updated.append(local) }
        }
        let changed = updated != sources
        if changed { updateSelection(updated) }
        importWarning = skipped > 0 ? "Skipped \(skipped) unsupported items. Choose local files." : nil
        return changed
    }

    private func updateSelection(_ updated: [URL]) {
        if updated.first != sources.first { info = nil }
        sources = updated
        importWarning = nil
        if tool.id == "mega" {
            // Calculate once per selection, not on every batch progress update.
            megaFormats = MediaFormats.choices(for: updated)
            if !megaFormats.contains(option), let first = megaFormats.first { option = first }
        }
        resetReport()
    }

    private func resetReport() {
        stopped = false
        failures.removeAll()
        results.removeAll()
    }

    private func start() {
        guard job == nil, canStart else { return }
        resetReport()
        current = 1
        let output = Q.outputDirectory
        let commands = sources.map { MediaJob(tool: tool, source: $0, value: value, output: output) }
        job = Task { @MainActor in
            defer { job = nil }
            await MediaJob.runBatch(commands, usingEngine: hasEngine, onStart: { current = $0 }) { input, result in
                switch result {
                case .success(let files): results += files
                case .failure(let error): failures[input] = error.localizedDescription
                }
            }
        }
    }

    private var report: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            if results.count > 1 {
                Text("\(results.count) files saved").font(.headline)
            }
            ForEach(results, id: \.self) { url in ResultFile(url: url) }
            ForEach(sources.filter { failures[$0] != nil }, id: \.self) { url in
                VStack(alignment: .leading, spacing: 4) {
                    Label(url.lastPathComponent, systemImage: "exclamationmark.triangle.fill")
                        .lineLimit(1).truncationMode(.middle).font(.headline)
                    Text(failures[url] ?? "").font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 4)
            }
        }
    }
}

private extension MediaEditor {
    var settings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if tool.id == "mega" {
                    megaOptions
                } else if tool.id == "voicesplit" {
                    splitOptions
                } else {
                    if let options = tool.options {
                        segmentedOptions(options)
                    } else if let numbers = tool.number, numbers.count >= 2 {
                        numberOptions(numbers[0]...numbers[1])
                    }
                    if let hint = tool.hint { secondary(hint) }
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    func secondary(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    func segmentedOptions(_ options: [String: String]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(tool.controlTitle).font(.headline)
            Picker(tool.controlTitle, selection: $option) {
                ForEach(tool.keys, id: \.self) { key in
                    Text(options[key] ?? key).tag(key)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
        }
    }

    func numberOptions(_ range: ClosedRange<Double>) -> some View {
        let frame = tool.id == "frame"
        let amount = Binding<Double>(get: {
            let current = Double(option.replacingOccurrences(of: ",", with: ".")) ?? range.lowerBound
            return current.isFinite ? min(max(current, range.lowerBound), range.upperBound) : range.lowerBound
        }, set: { newValue in
            option = frame ? String(format: "%.2f", newValue) : String(Int(newValue.rounded()))
        })
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tool.controlTitle).font(.headline)
                Spacer()
                TextField(tool.controlTitle, text: $option)
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                    .monospacedDigit().frame(width: 92)
                Stepper(tool.controlTitle, value: amount, in: range, step: frame ? 0.01 : 1)
                    .labelsHidden()
            }
            if frame, let last = info?.lastSeekTime, last > 0 {
                let end = min(range.upperBound, last)
                // Round in the binding so a long clip does not create millions of slider tick marks.
                Slider(value: Binding(get: { min(amount.wrappedValue, end) }, set: { amount.wrappedValue = $0 }),
                       in: 0...end) { Text("Frame time in seconds") }
                       minimumValueLabel: { Text("0 s") }
                       maximumValueLabel: { Text("\(end, specifier: "%.2f") s") }
                       .monospacedDigit().labelsHidden()
            } else if tool.id == "volume" {
                Slider(value: amount, in: range) { Text("Volume") }
                    minimumValueLabel: { Text("1%") }
                    maximumValueLabel: { Text("400%") }
                    .labelsHidden()
            }
        }
    }

    @ViewBuilder var megaOptions: some View {
        let formats = megaFormats
        if !formats.isEmpty {
            HStack {
                Text("Output format").font(.headline)
                Spacer()
                Picker("Output format", selection: $option) {
                    formatSection("Video", MediaFormats.video, formats)
                    formatSection("Audio", MediaFormats.audio, formats)
                    formatSection("Images", MediaFormats.image, formats)
                    formatSection("Subtitles", MediaFormats.subtitle, formats)
                }
                .labelsHidden().pickerStyle(.menu).frame(width: 162)
            }
            if option == "webp" && losslessWebP {
                secondary("This Mac uses lossless WebP encoding.")
            } else if !["wav", "flac", "caf", "aiff", "png", "bmp", "tiff", "ico", "tga", "ppm", "srt", "vtt", "ass"].contains(option) {
                Picker("Quality", selection: $quality) {
                    Text("Small file").tag("small")
                    Text("Normal").tag("normal")
                    Text("High").tag("high")
                }.pickerStyle(.segmented)
            }
            if MediaFormats.image.contains(option) {
                secondary(option == "pdf" ? "Creates a one-page PDF from each file’s first frame." : "Saves the first frame of each file.")
            } else if MediaFormats.subtitle.contains(option) {
                secondary("Uses the first text subtitle track in each file.")
            } else if MediaFormats.audio.contains(option) {
                secondary("Converts the first audio track in each file.")
            } else {
                secondary("Each file is converted separately. Your originals stay untouched.")
            }
        }
    }

    @ViewBuilder func formatSection(_ name: String, _ group: [String], _ formats: [String]) -> some View {
        let visible = group.filter { formats.contains($0) }
        if !visible.isEmpty {
            Section(name) {
                ForEach(visible, id: \.self) { ext in Text(ext.uppercased()).tag(ext) }
            }
        }
    }

    @ViewBuilder var splitOptions: some View {
        Picker("Method", selection: Binding(get: { useModel }, set: { modelChoice = $0 })) {
            Text("Stereo dialogue").tag(false)
            Text("Spleeter").tag(true)
        }.pickerStyle(.segmented)
        if useModel {
            if let options = tool.options { segmentedOptions(options) }
            secondary("Saves separate FLAC tracks using local models. Music and effects may overlap.")
            if modelError != nil {
                Button("Check models again") { checks += 1 }
            } else if !modelReady {
                HStack {
                    ProgressView().controlSize(.small)
                    secondary("Checking local Spleeter models…")
                }
            }
        } else {
            secondary("Estimates dialogue in the center of a stereo mix and saves the dialogue and remaining sound as two FLAC files. Other centered sounds may be included.")
        }
    }
}

private struct MediaThumbnail: View {
    let request: MediaJob.Preview?
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7).fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: request == nil ? "doc" : "film").font(.title).foregroundStyle(.secondary)
            }
        }
        .frame(width: 108, height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityHidden(true)
        .task(id: request) {
            image = nil
            guard let request else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let data = try await request.image()
                try Task.checkCancellation()
                image = NSImage(data: data)
            } catch { /* The full export reports decoding problems even when no thumbnail is available. */ }
        }
    }
}
