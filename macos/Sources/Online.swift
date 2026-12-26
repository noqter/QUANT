import Darwin
import AVFoundation
import Foundation
import SwiftUI

/// The URL and the output settings are derived from the same catalog entry.
/// Never forward arbitrary pasteboard text, tracking parameters or filenames to yt-dlp.
struct OnlineTool {
    enum Site: String {
        case yt, tiktok, twitch, kick, instagram, streamable, dailymotion, twitter

        var name: String {
            switch self {
            case .yt: "YouTube"
            case .tiktok: "TikTok"
            case .twitch: "Twitch"
            case .kick: "Kick"
            case .instagram: "Instagram"
            case .streamable: "Streamable"
            case .dailymotion: "Dailymotion"
            case .twitter: "X or Twitter"
            }
        }

        var placeholder: String {
            switch self {
            case .yt: "https://www.youtube.com/watch?v=…"
            case .tiktok: "https://www.tiktok.com/@…/video/…"
            case .twitch: "https://www.twitch.tv/videos/…"
            case .kick: "https://kick.com/…/videos/…"
            case .instagram: "https://www.instagram.com/reel/…"
            case .streamable: "https://streamable.com/…"
            case .dailymotion: "https://www.dailymotion.com/video/…"
            case .twitter: "https://x.com/…/status/…"
            }
        }

        var hint: String {
            switch self {
            case .yt: "Use a video or Shorts link. Playlist and start time settings are ignored."
            case .tiktok: "Use a video link or a short link from Share."
            case .twitch, .kick: "Use a clip or a past broadcast. Live streams are excluded."
            case .instagram: "Use a Reel or a video post. Only the first video is saved."
            case .streamable: "Use a link to a single Streamable clip."
            case .dailymotion: "Use a video link from Dailymotion or dai.ly."
            case .twitter: "Use a post link to save the first video, or link directly to a video."
            }
        }

        // Restrict extraction to this service, including redirects from short links.
        var extractors: String {
            switch self {
            case .yt: "youtube"
            case .tiktok: "tiktok,vm.tiktok"
            case .twitch: "twitch:clips,twitch:vod"
            case .kick: "kick:clip,kick:vod"
            case .instagram: "instagram"
            case .streamable: "streamable"
            case .dailymotion: "dailymotion"
            case .twitter: "twitter"
            }
        }
    }

    let site: Site
    let audio: Bool

    init?(_ id: String) {
        guard id.hasSuffix("audio") || id.hasSuffix("video"),
              let service = Site(rawValue: String(id.dropLast(5))) else { return nil }
        site = service
        audio = id.hasSuffix("audio")
    }

    var fileExtension: String { audio ? "mp3" : "mp4" }
    var choices: [String] {
        if audio { return ["128", "192", "320"] }
        switch site {
        case .instagram: return []
        case .tiktok: return ["auto", "clean"]
        case .yt: return ["360", "720", "1080", "2160"]
        default: return ["360", "720", "1080"]
        }
    }
    var defaultChoice: String {
        if audio { return "192" }
        switch site {
        case .instagram: return ""
        case .tiktok: return "auto"
        default: return "1080"
        }
    }

    func label(_ choice: String) -> String {
        if audio { return "\(choice) kb/s" }
        switch choice {
        case "auto": return "Best available"
        case "clean": return "No watermark"
        case "2160": return "4K"
        default: return "\(choice)p"
        }
    }

    func canonicalURL(_ text: String) -> String? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 8192,
              input.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !input.contains("\\") else { return nil }
        let raw = input.contains("://") ? input : "https://\(input)"
        guard let url = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.percentEncodedHost?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil,
              !url.percentEncodedPath.contains("%"), !url.percentEncodedPath.contains("//") else { return nil }
        let path = url.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parts = path.components(separatedBy: "/")
        guard let last = parts.last, !last.isEmpty else { return nil }

        func query(_ name: String) -> String? {
            guard let matches = url.queryItems?.filter({ $0.name == name }), matches.count == 1 else { return nil }
            return matches[0].value
        }
        func matches(_ value: String, _ pattern: String = "[a-zA-Z0-9_-]{1,199}") -> Bool {
            value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
        }
        func on(_ domain: String, _ extra: String...) -> Bool {
            host == domain || host == "www." + domain || extra.contains(host)
        }

        switch site {
        case .yt:
            let code: String?
            if host == "youtu.be", parts.count == 1 {
                code = last
            } else if on("youtube.com", "m.youtube.com", "music.youtube.com") {
                if path == "watch" {
                    code = query("v")
                } else if parts.count == 2, ["shorts", "embed", "live"].contains(parts[0]) {
                    code = last
                } else { return nil }
            } else { return nil }
            guard let code, matches(code, "[a-zA-Z0-9_-]{11}") else { return nil }
            return "https://www.youtube.com/watch?v=\(code)"
        case .tiktok:
            if ["vm.tiktok.com", "vt.tiktok.com"].contains(host), parts.count == 1,
               matches(last, "[a-zA-Z0-9_-]{4,64}") {
                return "https://\(host)/\(last)/"
            }
            guard on("tiktok.com", "m.tiktok.com") else { return nil }
            if parts.count == 2, parts[0] == "t", matches(last, "[a-zA-Z0-9_-]{4,64}") {
                return "https://www.tiktok.com/t/\(last)/"
            }
            guard parts.count == 3, matches(parts[0], "@[a-zA-Z0-9_.-]{1,64}"),
                  parts[1] == "video", matches(last, "[0-9]{10,24}") else { return nil }
            return "https://www.tiktok.com/\(path)"
        case .twitch:
            if host == "clips.twitch.tv", parts.count == 1, matches(last) {
                return "https://clips.twitch.tv/\(last)"
            }
            guard on("twitch.tv", "m.twitch.tv") else { return nil }
            if parts.count == 2, parts[0] == "videos", matches(last, "[0-9]{1,20}") {
                return "https://www.twitch.tv/videos/\(last)"
            }
            guard parts.count == 3, matches(parts[0]), parts[1] == "clip", matches(last) else { return nil }
            return "https://www.twitch.tv/\(path)"
        case .kick:
            guard on("kick.com"), matches(parts[0]) else { return nil }
            if parts.count == 3, parts[1] == "videos", let uuid = UUID(uuidString: last) {
                return "https://kick.com/\(parts[0])/videos/\(uuid.uuidString.lowercased())"
            }
            let clip: String?
            if parts.count == 1 { clip = query("clip") }
            else if parts.count == 3, parts[1] == "clips" { clip = last }
            else { return nil }
            guard let clip, matches(clip, "clip_[a-zA-Z0-9_-]{1,194}") else { return nil }
            return "https://kick.com/\(parts[0])/clips/\(clip)"
        case .instagram:
            guard on("instagram.com", "m.instagram.com"), matches(last),
                  parts.count == 2 || (parts.count == 3 && matches(parts[0], "[a-zA-Z0-9_][a-zA-Z0-9_.]{0,29}")) else { return nil }
            let kind = parts[parts.count - 2]
            guard ["p", "tv", "reel", "reels"].contains(kind) else { return nil }
            return "https://www.instagram.com/\(kind == "reels" ? "reel" : kind)/\(last)/"
        case .streamable:
            guard on("streamable.com"), parts.count == 1 || (parts.count == 2 && parts[0] == "e"),
                  matches(last, "[a-zA-Z0-9]{2,32}") else { return nil }
            return "https://streamable.com/\(last)"
        case .dailymotion:
            guard (on("dailymotion.com") && parts.count == 2 && parts[0] == "video") ||
                  (host == "dai.ly" && parts.count == 1), matches(last),
                  let code = last.components(separatedBy: "_").first,
                  matches(code, "[a-zA-Z0-9]{3,199}") else { return nil }
            return "https://www.dailymotion.com/video/\(code)"
        case .twitter:
            guard on("x.com") || on("twitter.com", "mobile.twitter.com"),
                  parts.count == 3 || parts.count == 5,
                  matches(parts[0], "[a-zA-Z0-9_]{1,15}"), parts[1] == "status",
                  matches(parts[2], "[0-9]{1,20}") else { return nil }
            var result = "https://twitter.com/\(parts[0])/status/\(parts[2])"
            if parts.count == 5 {
                guard ["video", "photo"].contains(parts[3]), matches(last, "[1-9][0-9]?") else { return nil }
                if parts[3] == "video" { result += "/video/\(last)" }
            }
            return result
        }
    }

    func arguments(for text: String, choice: String, ffmpeg: URL, node: URL?) throws -> [String] {
        guard let address = canonicalURL(text) else {
            throw QError("Enter a link to a single public video on \(site.name).")
        }
        guard choices.isEmpty ? choice.isEmpty : choices.contains(choice) else {
            throw QError("Choose a supported quality.")
        }
        var arguments = [
            "--ignore-config", "--no-plugin-dirs", "--no-remote-components", "--no-cache-dir",
            "--no-cookies", "--no-cookies-from-browser", "--no-mark-watched",
            "--use-extractors", site.extractors, "--no-playlist", "--playlist-items", "1",
            "--match-filters", "!is_live", "--no-overwrites", "--socket-timeout", "20",
            "--retries", "2", "--fragment-retries", "2", "--extractor-retries", "1",
            "--abort-on-unavailable-fragments", "--color", "never",
            "--no-simulate", "--no-quiet", "--print", "before_dl:TRANSFER:%(duration)s", "--print", "after_move:TITLE:%(title)j",
            "--progress", "--newline", "--progress-delta", "0.5",
            "--progress-template", OnlineTransferProgress.template,
            "--progress-template", "postprocess:PROCESSING",
            "--ffmpeg-location", ffmpeg.path, "--no-js-runtimes", "-o", "media.%(ext)s"
        ]
        if let node { arguments += ["--js-runtimes", "node:\(node.path)"] }
        if audio {
            arguments += ["-f", "ba/b", "-x", "--audio-format", "mp3", "--audio-quality", "\(choice)K"]
        } else {
            let filter = choice == "clean" ? "[format_note!*=?watermarked]" : ""
            func video(_ limit: String) -> String { "bv*\(filter)\(limit)+ba/b\(filter)\(limit)" }
            // Some clips have only one rendition. Enforce the requested cap locally in that case.
            let selector = Int(choice) != nil ? video("[height<=\(choice)]") + "/" + video("") : video("")
            arguments += ["-t", "mp4", "-f", selector]
        }
        return arguments + ["--", address]
    }
}

/// A split download reports separate video and audio totals. A stream without
/// Content-Length can report a misleading zero percent until the final packet.
struct OnlineTransferProgress {
    static let template = "download:QUANT:%(progress.status)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(info.vcodec)s|%(info.acodec)s"
    let label: String
    let percent: Double?

    init?(_ line: String) {
        guard line.hasPrefix("QUANT:") else { return nil }
        let fields = line.dropFirst(6).split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 7, fields[0] == "downloading" || fields[0] == "finished" else { return nil }
        let amount = max(0, Int64(fields[1]) ?? 0)
        let total = Double(fields[2]) ?? Double(fields[3]) ?? 0
        if fields[0] == "finished" { percent = 100 }
        else if total.isFinite && total > 0 { percent = min(99, 100 * Double(amount) / total) }
        else { percent = nil }
        var text = fields[5] == "none" ? "Downloading audio" : fields[6] == "none" ? "Downloading video" : "Downloading"
        if amount > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: amount, countStyle: .file)
        }
        if let speed = Double(fields[4]), speed >= 1, speed < Double(Int64.max) {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
        }
        label = text
    }
}

/// Own exactly the directory created for this transfer, even if its path is later replaced.
final class OnlineStage: @unchecked Sendable {
    let url: URL
    private let device: dev_t
    private let inode: ino_t
    private let lock = NSLock()
    private var discarded = false

    init(in folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.resolvingSymlinksInPath().appendingPathComponent(".quant-download-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
            throw QError("Could not verify the temporary download folder.")
        }
        device = metadata.st_dev
        inode = metadata.st_ino
    }

    var isOriginal: Bool {
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFDIR
            && metadata.st_dev == device && metadata.st_ino == inode
    }

    func discard() {
        lock.lock()
        defer { lock.unlock() }
        guard !discarded, isOriginal else { return }
        do {
            try FileManager.default.removeItem(at: url)
            discarded = true
        } catch {
            // A shutdown cleanup and normal unwinding can overlap on a slow volume.
            discarded = !isOriginal
        }
    }
}

/// Keep jobs alive here until cleanup finishes, even after SwiftUI releases their views.
@MainActor
enum OnlineJobs {
    private struct Entry {
        let task: Task<Void, Never>
        var stage: OnlineStage?
    }
    private static var jobs = [UUID: Entry]()
    private static var quitting = false

    static func start(_ operation: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never>? {
        guard !quitting else { return nil }
        let id = UUID()
        let task = Task {
            defer { jobs.removeValue(forKey: id) }
            await operation(id)
        }
        jobs[id] = Entry(task: task)
        return task
    }

    static func track(_ stage: OnlineStage, id: UUID) {
        jobs[id]?.stage = stage
    }

    static func prepareForQuit() async {
        quitting = true
        for job in jobs.values { job.task.cancel() }
        // The process escalates after 500 ms. Allow normal cleanup first, then make
        // a bounded best effort if a file handle is still waiting for EOF.
        let clock = ContinuousClock()
        let start = clock.now
        var cleaning = false
        while !jobs.isEmpty && clock.now < start + .seconds(2) {
            if !cleaning && clock.now >= start + .seconds(1) {
                cleaning = true
                let pending = jobs.values.compactMap(\.stage)
                DispatchQueue.global(qos: .userInitiated).async { pending.forEach { $0.discard() } }
            }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { break }
        }
    }
}

struct OnlineDownload {
    let tool: OnlineTool
    let link: String
    let choice: String
    let report: @MainActor @Sendable (String, Double?) -> Void

    func save(_ jobID: UUID) async throws -> URL {
        try Task.checkCancellation()
        guard let downloader = Q.executable("yt-dlp"), let ffmpeg = Q.executable("ffmpeg"),
              Q.executable("ffprobe") != nil else {
            throw QError("This tool needs yt-dlp, FFmpeg and ffprobe. Check the tools in Settings.")
        }
        let node = Q.executable("node")
        let args = try tool.arguments(for: link, choice: choice, ffmpeg: ffmpeg, node: node)
        return try await receive(jobID, from: downloader, arguments: args, in: Q.outputDirectory)
    }

    func receive(_ jobID: UUID, from downloader: URL, arguments args: [String], in folder: URL) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        let working = try OnlineStage(in: folder)
        defer { working.discard() }
        await OnlineJobs.track(working, id: jobID)
        try Task.checkCancellation()
        let stage = working.url

        let transfer = try await fetch(downloader, args, in: stage)
        try Task.checkCancellation()
        await report("Checking the downloaded file…", nil)
        var file = stage.appendingPathComponent("media.\(tool.fileExtension)")
        guard working.isOriginal,
              let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true, (attributes.fileSize ?? 0) > 0 else {
            throw QError("No media was saved. Check that the link is public and the broadcast has ended.")
        }
        let probe = try await verify(file)
        if transfer.unknownLength {
            let incomplete = QError("The transfer ended before the file was complete. Check your connection and try again.")
            // An extractor can turn a partial source into a valid, shorter MP3.
            // Allow rounding and codec delay in the advertised duration.
            if let expected = transfer.expectedDuration, expected.isFinite,
               let actual = Double(probe.format.duration ?? ""), actual + max(2, expected * 0.02) < expected {
                throw incomplete
            }
            // A fast-start MP4 can retain a complete index even after an early EOF.
            // Check for a readable tail before encoding or publishing the download.
            do {
                _ = try await Q.run("ffmpeg", [
                    "-nostdin", "-v", "error", "-xerror", "-abort_on", "empty_output",
                    "-sseof", "-1", "-protocol_whitelist", "file,pipe", "-i", file.path,
                    "-map", tool.audio ? "0:a:0" : "0:V:0", "-c", "copy", "-copyinkf", "-f", "null", "-"
                ])
            } catch {
                try Task.checkCancellation()
                throw incomplete
            }
        }
        if tool.audio, let rate = Int(choice), let track = probe.audio, !track.withinBitrateLimit(rate) {
            // yt-dlp copies existing MP3s. Avoid another lossy encode unless they exceed the cap.
            await report("Encoding MP3 at \(rate) kb/s…", nil)
            let encoded = stage.appendingPathComponent("encoded.mp3")
            _ = try await Q.run("ffmpeg", [
                "-nostdin", "-hide_banner", "-v", "error", "-n", "-protocol_whitelist", "file,pipe",
                "-i", file.path, "-map", "0:a:0", "-vn", "-c:a", "libmp3lame", "-b:a", "\(rate)k", encoded.path
            ])
            guard try await verify(encoded).audio?.withinBitrateLimit(rate) == true else {
                throw QError("Could not encode the selected MP3 bitrate.")
            }
            file = encoded
        } else if !tool.audio {
            file = try await prepareVideo(file, probe: probe)
        }
        try Task.checkCancellation()
        // Only a verified file leaves the private working folder. Q sanitizes the display title.
        let output = try Q.uniqueOutput(transfer.title ?? tool.site.name, ext: tool.fileExtension)
        var info = stat()
        guard working.isOriginal, lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1 else { throw QError("The temporary media file changed unexpectedly.") }
        try Task.checkCancellation()
        try fm.moveItem(at: file, to: output)
        return output
    }

    private func prepareVideo(_ file: URL, probe: Probe) async throws -> URL {
        let limit = Int(choice).flatMap { probe.videoHeight > $0 ? $0 : nil }
        // Remuxing WebM into an MP4 container does not guarantee QuickTime playback.
        // Leave playable files alone unless they exceed the selected display height.
        if limit == nil, (try? await AVURLAsset(url: file).load(.isPlayable)) == true { return file }
        try Task.checkCancellation()
        await report(limit.map { "Resizing to \($0)p…" } ?? "Converting for Mac playback…", nil)
        let output = file.deletingLastPathComponent().appendingPathComponent("converted.mp4")
        var arguments = [
            "-nostdin", "-hide_banner", "-v", "error", "-n", "-protocol_whitelist", "file,pipe",
            "-i", file.path, "-map", "0:V:0", "-map", "0:a:0?", "-vf",
            limit.map { "scale=-2:\($0)" } ?? "pad=ceil(iw/2)*2:ceil(ih/2)*2",
            "-c:v", "libx264", "-preset", "veryfast", "-threads", "2", "-crf", "19", "-pix_fmt", "yuv420p"
        ]
        arguments += probe.audio?.codec_name == "aac" ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
        _ = try await Q.run("ffmpeg", arguments + ["-movflags", "+faststart", output.path])
        let result = try await verify(output)
        guard result.videoHeight <= (limit ?? Int.max), probe.audio == nil || result.audio != nil,
              (try? await AVURLAsset(url: output).load(.isPlayable)) == true else {
            throw QError("Could not prepare a playable MP4 at the requested resolution.")
        }
        return output
    }

    private struct Probe: Decodable {
        struct Format: Decodable {
            let format_name: String
            let duration: String?
        }
        struct Track: Decodable {
            struct Transform: Decodable { let rotation: Int? }
            struct Flags: Decodable { let attached_pic: Int? }
            let codec_type: String
            let codec_name: String?
            let width, height: Int?
            let bit_rate: String?
            let side_data_list: [Transform]?
            let disposition: Flags?

            func withinBitrateLimit(_ kbps: Int) -> Bool {
                guard let bps = Double(bit_rate ?? ""), bps > 0 else { return false }
                return (bps / 1_000).rounded() <= Double(kbps)
            }
        }
        let streams: [Track]
        let format: Format
        var audio: Track? { streams.first { $0.codec_type == "audio" } }
        var videoHeight: Int {
            guard let video = streams.first(where: { $0.codec_type == "video" && $0.disposition?.attached_pic != 1 })
                else { return 0 }
            let angle = video.side_data_list?.compactMap(\.rotation).first ?? 0
            return (abs(angle % 180) == 90 ? video.width : video.height) ?? 0
        }
    }

    private func verify(_ file: URL) async throws -> Probe {
        let result = try await Q.run("ffprobe", [
            "-v", "error", "-protocol_whitelist", "file,pipe",
            "-show_entries", "stream=codec_type,codec_name,width,height,bit_rate:stream_side_data=rotation:stream_disposition=attached_pic:format=format_name,duration",
            "-of", "json", "-i", file.path
        ])
        let probe = try JSONDecoder().decode(Probe.self, from: Data(result.utf8))
        guard tool.audio ? probe.audio != nil : probe.videoHeight > 0 else {
            throw QError(tool.audio ? "The post has no audio track." : "The post has no video track.")
        }
        guard probe.format.format_name.split(separator: ",").contains(Substring(tool.fileExtension)),
              !tool.audio || probe.audio?.codec_name == "mp3" else {
            throw QError("The service returned a file that isn’t a valid \(tool.fileExtension.uppercased()).")
        }
        return probe
    }

    private struct Transfer {
        var title: String?
        var expectedDuration: Double?
        var unknownLength = false
    }

    // FileHandle.bytes can serialize blocking reads across unrelated pipes.
    // Give each process its own reader so a stalled transfer cannot delay another.
    private static func lines(_ handle: FileHandle) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            DispatchQueue.global(qos: .utility).async {
                defer { try? handle.close() }
                var buffer = [UInt8](repeating: 0, count: 8192)
                var line: [UInt8] = []
                func emit() {
                    if !line.isEmpty { continuation.yield(String(decoding: line, as: UTF8.self)) }
                    line.removeAll(keepingCapacity: true)
                }
                while true {
                    let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                    if count == 0 { emit(); continuation.finish(); return }
                    if count < 0 {
                        if errno == EINTR { continue }
                        continuation.finish(throwing: QError("Could not read the download status."))
                        return
                    }
                    for byte in buffer.prefix(count) {
                        if byte == 10 || byte == 13 { emit() }
                        else if line.count < 8192 { line.append(byte) }
                    }
                }
            }
        }
    }

    private func fetch(_ executable: URL, _ args: [String], in stage: URL) async throws -> Transfer {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.currentDirectoryURL = stage
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        process.environment = [
            "PATH": ([executable.deletingLastPathComponent().path] + Q.folders).joined(separator: ":"),
            "HOME": stage.path, "LANG": "en_US.UTF-8", "TMPDIR": FileManager.default.temporaryDirectory.path
        ]
        try Task.checkCancellation()
        // Register before launch so a fast exit cannot be missed while the final
        // progress messages are being drained on a different executor.
        let finished = DispatchGroup()
        finished.enter()
        process.terminationHandler = { _ in finished.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            finished.leave()
            throw error
        }
        // Keep the original process group while the leader is alive. A launcher may
        // exit on TERM before its FFmpeg/Node child has closed our progress pipe.
        let pid = process.processIdentifier
        let ownsGroup = pid > 1 && getpgid(pid) == pid
        @Sendable func stop() {
            guard pid > 1 else { return }
            @Sendable func signal(_ value: Int32) {
                // Never address a new process which has reused the leader's PID.
                let orphanedGroup = ownsGroup && getpgid(pid) == -1 && errno == ESRCH
                guard process.isRunning || orphanedGroup else { return }
                _ = Darwin.kill(ownsGroup ? -pid : pid, value)
            }
            finished.enter()
            signal(SIGTERM)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
                signal(SIGKILL)
                finished.leave()
            }
        }
        return try await withTaskCancellationHandler {
            var transfer = Transfer()
            var diagnostic = ""
            var readError: Error?
            do {
                for try await line in Self.lines(pipe.fileHandleForReading) {
                    try Task.checkCancellation()
                    if let progress = OnlineTransferProgress(line) {
                        if progress.percent == nil { transfer.unknownLength = true }
                        await report(progress.label, progress.percent)
                    } else if line.hasPrefix("TRANSFER:") {
                        transfer.expectedDuration = Double(line.dropFirst("TRANSFER:".count))
                        await report("Connecting to the media server…", nil)
                    } else if line == "PROCESSING" {
                        await report("Preparing \(tool.fileExtension.uppercased())…", nil)
                    } else if line.hasPrefix("TITLE:") {
                        transfer.title = try? JSONDecoder().decode(String.self, from: Data(line.dropFirst(6).utf8))
                    } else if (line.hasPrefix("WARNING:") || line.hasPrefix("[download]")) && line.contains("Retrying") {
                        await report("Connection interrupted. Retrying…", nil)
                    } else if line.hasPrefix("ERROR") || line.contains("error:") {
                        diagnostic = String(line.prefix(2000)).lowercased()
                    }
                }
            } catch {
                if !Task.isCancelled { stop() }
                readError = error
            }
            await withCheckedContinuation { continuation in
                finished.notify(queue: .global(qos: .utility)) { continuation.resume() }
            }
            try Task.checkCancellation()
            if let readError { throw readError }
            guard process.terminationStatus == 0 else { throw message(for: diagnostic) }
            return transfer
        } onCancel: {
            stop()
        }
    }

    // Extractor diagnostics can contain signed media URLs or instructions to import cookies.
    // Report useful causes without exposing those details or asking for credentials.
    private func message(for detail: String) -> QError {
        if ["sign in", "login", "log in", "private video", "cookies", "drm"].contains(where: detail.contains) {
            return QError("This video requires access or is protected. Choose a public video that plays without signing in.")
        }
        if detail.contains("requested format") {
            if choice == "clean" {
                return QError("No unmarked version was available. Try Best available.")
            }
            return QError("The requested format isn’t available for this video. Try another quality or link.")
        }
        if detail.contains("429") || detail.contains("too many requests") {
            return QError("The service is limiting requests. Try again later.")
        }
        if detail.contains("no space left") { return QError("Free some space on the output disk and try again.") }
        if detail.contains("timed out") || detail.contains("network") {
            return QError("Couldn’t reach \(tool.site.name). Check your connection and try again.")
        }
        if detail.contains("no such option") || detail.contains("unrecognized option") {
            return QError("This version of yt-dlp is incompatible. Check the tools in Settings.")
        }
        return QError("Couldn’t download the video. Check that it plays publicly on \(tool.site.name) and try again.")
    }
}

struct DownloadPanel: View {
    let id: String
    @State private var address = ""
    @State private var choice: String
    @State private var task: Task<Void, Never>?
    @State private var status = ""
    @State private var percent: Double?
    @State private var result: URL?
    @State private var issue: String?

    init(id: String) {
        self.id = id
        _choice = State(initialValue: OnlineTool(id)?.defaultChoice ?? "")
    }

    @MainActor static func prepareForQuit() async {
        await OnlineJobs.prepareForQuit()
    }

    var body: some View {
        if let tool = OnlineTool(id) {
            controls(tool)
                .onChange(of: address) { reset() }
                .onChange(of: choice) { reset() }
                .onDisappear { task?.cancel() }
        } else {
            Text("This download tool is unavailable.").foregroundStyle(.secondary)
        }
    }

    private func controls(_ tool: OnlineTool) -> some View {
        let valid = tool.canonicalURL(address) != nil
        let running = task != nil
        return VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TextField(tool.site.placeholder, text: $address)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Public video link for \(tool.site.name)")
                        PasteButton(payloadType: String.self) { payloads in
                            if let text = payloads.first {
                                address = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    }
                    .controlSize(.large)
                    if !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !valid {
                        Label("Enter a link to a single public video on \(tool.site.name).",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).font(.callout)
                    }
                    Text(tool.site.hint).font(.callout).foregroundStyle(.secondary)
                }.padding(6)
            } label: {
                Label("Public video link", systemImage: "link")
            }
            .disabled(running)

            if tool.choices.isEmpty {
                LabeledContent("Video quality", value: "Best available")
            } else {
                let title = tool.audio ? "Maximum MP3 bitrate" : tool.site == .tiktok ? "Video version" : "Maximum resolution"
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.headline)
                    Picker(title, selection: $choice) {
                        ForEach(tool.choices, id: \.self) { value in Text(tool.label(value)).tag(value) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(running)
                    if tool.audio {
                        Text("Existing MP3 audio at or below this bitrate is kept without re-encoding.")
                            .foregroundStyle(.secondary).font(.callout)
                    } else if tool.site == .tiktok {
                        Text("“No watermark” skips sources flagged as watermarked. Embedded logos remain.")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
            }

            Text("Only save material you own or have permission to download. No sign-in or browser cookies are used.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                Button {
                    start(tool)
                } label: {
                    Label("Download \(tool.fileExtension.uppercased())", systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!valid || running)

                if running {
                    Button("Cancel", role: .cancel) {
                        task?.cancel()
                        status = "Cancelling…"
                        percent = nil
                    }
                    .disabled(task?.isCancelled == true)
                }
            }

            if running {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(status)
                        Spacer()
                        if let percent { Text("\(Int(percent.rounded()))%").monospacedDigit() }
                    }
                    ProgressView(value: percent, total: 100).progressViewStyle(.linear)
                        .accessibilityLabel(status)
                }
            } else if let result {
                ResultFile(url: result)
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).textSelection(.enabled)
            } else if !status.isEmpty {
                Text(status).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reset() {
        guard task == nil else { return }
        result = nil
        issue = nil
        status = ""
        percent = nil
    }

    private func start(_ tool: OnlineTool) {
        guard task == nil, let link = tool.canonicalURL(address) else { return }
        reset()
        status = "Looking up the video…"
        let download = OnlineDownload(tool: tool, link: link, choice: choice) { message, value in
            guard !Task.isCancelled else { return }
            status = message
            percent = value
        }
        task = OnlineJobs.start { jobID in
            defer { task = nil }
            do {
                result = try await download.save(jobID)
            } catch {
                if Task.isCancelled { status = "Download cancelled." }
                else { issue = error.localizedDescription }
            }
        }
    }
}
