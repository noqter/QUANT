// Local H.264 end-to-end fixture. Build with CameraStreamTests.swift and
// -D CAMERA_VIDEO_TESTS. No live capture, visible window or external listener.
import AppKit
import Combine
import Foundation
import ImageIO

private enum AVC {
    static let steady = 90
    static let frames = steady + 24

    /// A generated moving pattern with the same 16-cell pixel code as the
    /// JPEG test. Render one color bar per bit, including the 0xA prefix.
    static func generate(height: Int) throws -> [Frame] {
        let width = height * 16 / 9
        guard let ffmpeg = Q.executable("ffmpeg") else { throw QError("Local FFmpeg is required.") }
        var filters = ["testsrc2=size=\(width)x\(height):rate=30", "drawbox=x=0:y=(ih-40)/2:w=iw:h=40:t=fill:c=black"]
        for bit in 0..<16 {
            let code = "bitand(n+\(0xA001),\(1 << bit))"
            filters.append("drawbox=x=\(bit * width/16):y=(ih-40)/2:w=\(width/16):h=40:t=fill:c=white:enable='\(code)'")
        }
        let process = Process(), pipe = Pipe()
        process.executableURL = ffmpeg
        process.standardOutput = pipe
        process.arguments = ["-nostdin", "-v", "error", "-f", "lavfi", "-i", filters.joined(separator: ","),
                             "-frames:v", String(frames), "-an", "-pix_fmt", "yuv420p", "-c:v", "libx264",
                             "-threads", "2", "-profile:v", "baseline", "-level:v", "3.1", "-preset", "veryfast",
                             "-tune", "zerolatency", "-b:v", height == 540 ? "1400k" : "2200k",
                             "-x264-params", "aud=1:repeat-headers=1:scenecut=0:keyint=30:min-keyint=30:bframes=0",
                             "-f", "h264", "pipe:1"]
        try process.run()
        let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "Could not generate \(height)p AVC fixture.")

        let delimiter = Data([0, 0, 0, 1, 9])
        var positions = [Int](), index = bytes.startIndex
        while let match = bytes.range(of: delimiter, in: index..<bytes.endIndex) {
            positions.append(match.lowerBound)
            index = match.upperBound
        }
        try check(positions.first == 0 && positions.count == frames, "Incorrect Annex B picture count.")
        positions.append(bytes.endIndex)
        return try (0..<frames).map { offset in
            let unit = bytes[positions[offset]..<positions[offset+1]]
            let key = unit.range(of: Data([0,0,1,0x67])) != nil
            try check(key == offset.isMultiple(of: 30) && unit.count <= 640_000, "Unexpected AVC key interval or size.")
            return Frame(id: offset + 1, bytes: wrap(unit, key: key))
        }
    }

    static func wrap(_ data: Data, key: Bool) -> Data {
        var record = Data([key ? 1 : 2])
        withUnsafeBytes(of: UInt32(data.count).bigEndian) { record.append(contentsOf: $0) }
        record.append(data)
        return record
    }

    /// OBS receives freshly encoded JPEGs, so compare decoded pixels rather
    /// than the bytes sent by the phone. Check the original resolution too.
    static func jpegTag(_ data: Data, height: Int) throws -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw QError("OBS did not receive a decodable JPEG.")
        }
        try check(image.height == height && image.width == height*16/9,
                  "OBS got \(image.width)x\(image.height) for \(height)p input.")
        let id = Scene.tag(image)
        try check((1...frames).contains(id), "Corrupt JPEG pixel ID \(id).")
        return id
    }

    // Keep uploading when the main actor is deliberately stalled below.
    static func transmit(_ frames: [Frame], _ phone: Phone, _ previous: Int, _ log: Log, start: Double) async throws {
        for frame in frames {
            let target = start + Double(frame.id - 1) / 30
            if target > now() { try await Task.sleep(nanoseconds: UInt64(max(0, target - now()) * 1e9)) }
            let sequence = previous + frame.id
            log.record(\.sent, frame.id)
            try await phone.request("video", sequence: sequence, bytes: frame.bytes, previous: sequence - 1)
            log.record(\.receipt, frame.id)
        }
    }
}

private struct VideoResult: Codable {
    let packets: [Int]
    let timing: Timeline
}

@MainActor
private final class VideoConnection {
    let controller = BridgeSession()
    private(set) var sequence = 0
    private(set) var phone: Phone!
    private(set) var url: URL!

    func connect(firstFrame: Data) async throws {
        sequence = 0
        controller.start(BridgeSelection(mode: "wificam", ip: "127.0.0.1", display: 0, route: 0, typing: false))
        try await CameraStreamTests.wait("pairing URL") { self.controller.phase != .preparing }
        guard controller.phase == .scanning, let endpoint = URL(string: controller.obs),
              endpoint.scheme == "http", endpoint.host == "127.0.0.1" else { throw QError(controller.message) }
        url = endpoint
        phone = try Phone(controller.address, pin: controller.fingerprint)
        let code = try await phone.post("pair")
        try await CameraStreamTests.wait("approval") { self.controller.phase == .confirming }
        try check(code == Data(controller.code.utf8), "Camera pairing mismatch.")
        try await phone.request("video", sequence: 1, bytes: firstFrame, expecting: [403])
        controller.approve()
        try await CameraStreamTests.wait("connection") { self.controller.phase == .connected }
    }

    func close() {
        phone?.session.invalidateAndCancel()
        controller.stop()
    }

    @discardableResult
    func get(_ action: String, status: Int) async throws -> Data {
        let (data, response) = try await phone.session.data(from: url.appendingPathComponent(action))
        let actual = (response as? HTTPURLResponse)?.statusCode ?? 0
        try check(actual == status, "OBS /\(action) returned \(actual) instead of \(status).")
        if action == "frame" && status == 200 { try check(response.mimeType == "image/jpeg", "Wrong OBS image type.") }
        return data
    }

    func next() -> Int {
        sequence += 1
        return sequence
    }

    func expectFrame(_ id: Int?, height: Int = 540, codec: String = "H.264") async throws {
        try await CameraStreamTests.wait("camera frame \(id.map(String.init) ?? "clear")") {
            self.controller.preview.map(Scene.tag) == id
        }
        try check(controller.camera.codec == (id == nil ? "" : codec), "Wrong camera codec label.")
        try await get("status", status: id == nil ? 204 : 200)
        let jpeg = try await get("frame", status: id == nil ? 204 : 200)
        if let id {
            let observed = try AVC.jpegTag(jpeg, height: height)
            try check(observed == id, "Expected snapshot \(id), got \(observed).")
        } else {
            try check(jpeg.isEmpty, "A cleared snapshot retained image data.")
        }
    }

    func clear() async throws {
        try await phone.post("clear", sequence: next())
        try await expectFrame(nil)
    }

    func validate(_ frames: [Frame]) async throws {
        let first = frames[0].bytes, delta = frames[1].bytes
        try await phone.request("video", sequence: next(), bytes: delta, expecting: [415])
        try await clear()
        // The entire POST must be validated before the first AU is forwarded.
        let four = frames.prefix(4).reduce(into: Data()) { $0.append($1.bytes) }
        let malformed = [Data(), Data([3,0,0,0,4,0,0,0,1]), first.dropLast(), first + delta.dropLast(),
                         four + frames[4].bytes]
        for bytes in malformed {
            try await phone.request("video", sequence: next(), bytes: bytes, expecting: [400])
        }
        try await expectFrame(nil)
        // The group is valid, but the AU claims to be an IDR without an SPS.
        // The native decoder fails asynchronously and signals the phone via Node.
        let invalid = AVC.wrap(Data([0,0,0,1,0x65,0x88,0xff]), key: true)
        try await phone.post("video", sequence: next(), bytes: invalid)
        var failed = false
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 20_000_000)
            let result = try await phone.request("video", sequence: next(), bytes: delta, expecting: [200,415])
            if result.status == 415 { failed = true; break }
        }
        try check(failed && controller.preview == nil, "Native decoder failure never reached the phone.")
        let jpeg = try Scene.frames(height: 540, count: 8)[7].bytes
        try await phone.post("put", sequence: next(), bytes: jpeg)
        try await expectFrame(8, codec: "JPEG")
        try await clear()
        try await phone.post("video", sequence: next(), bytes: four)
        try await expectFrame(4)  // Snapshot without a stream watcher.

        // Deliberately reverse two HTTPS uploads on separate connections.
        let before = sequence, fifth = next(), sixth = next()
        async let later = phone.request("video", sequence: sixth, bytes: frames[5].bytes, previous: fifth)
        try await Task.sleep(nanoseconds: 25_000_000)
        try await phone.request("video", sequence: fifth, bytes: frames[4].bytes, previous: before)
        _ = try await later
        try await expectFrame(6)
        try await phone.post("video", sequence: fifth, bytes: first)
        try await phone.post("clear", sequence: before)
        try await Task.sleep(nanoseconds: 60_000_000)
        try await expectFrame(6)
        try await phone.post("video", sequence: next(), bytes: frames[6].bytes + frames[7].bytes)
        try await expectFrame(8)
        try await phone.post("video", sequence: next(), bytes: frames[8].bytes + frames[9].bytes + frames[10].bytes)
        try await expectFrame(11)

        // The same missing predecessor cannot consume two reorder slots.
        let missing = next(), waiting = next(), duplicate = next()
        async let pending = phone.request("video", sequence: waiting, bytes: frames[12].bytes, previous: missing)
        try await Task.sleep(nanoseconds: 25_000_000)
        try await phone.request("video", sequence: duplicate, bytes: frames[12].bytes, previous: missing, expecting: [429])
        try await clear()
        _ = try await pending
        try await phone.post("video", sequence: missing, bytes: first)
        try await phone.post("put", sequence: waiting, bytes: jpeg)
        try await Task.sleep(nanoseconds: 60_000_000)
        try await expectFrame(nil)
        try await phone.request("video", sequence: next(), bytes: delta, expecting: [415])
        try await clear()

        // The maximum legal body crosses multiple pipe reads. Annex B permits
        // trailing zero bytes, so this is still the exact same first picture.
        let padded = first.dropFirst(5) + Data(repeating: 0, count: 640_005 - first.count)
        try await phone.post("video", sequence: next(), bytes: AVC.wrap(padded, key: true))
        try await expectFrame(1)
        try await clear()

        // Keep a reader across AVC -> JPEG -> AVC. Once it sees JPEG 8, late
        // macOS echoes 1...4 must not leak into the new session starting at 31.
        let log = Log(height: 540, frames: [])
        let watcher = try MJPEG(url: url)
        defer { watcher.shutdown() }
        let reader = Task.detached {
            try watcher.read { bytes, at in
                log.record(\.obs, try AVC.jpegTag(bytes, height: 540), at: at)
            }
        }
        try await phone.post("video", sequence: next(), bytes: four)
        try await phone.post("put", sequence: next(), bytes: jpeg)
        try await phone.post("video", sequence: next(), bytes: frames[30].bytes)
        try await expectFrame(31)
        try await clear()
        try await reader.value
        let ids = log.snapshot().obs.map(\.id)
        guard let fallback = ids.firstIndex(of: 8) else { throw QError("OBS missed the JPEG fallback.") }
        try check(ids.last == 31 && ids.dropFirst(fallback+1).allSatisfy { $0 == 31 },
                  "OBS replayed an old JPEG across codec sessions: \(ids).")
        print("Approval, malformed groups, 415 fallback, 429 backpressure, order, stale uploads, snapshot and clear OK.")
    }

    func run(_ frames: [Frame], height: Int) async throws -> VideoResult {
        let log = Log(height: height, frames: [])
        let surface = try LayerProbe(camera: controller.camera, log: log)
        let observation = controller.camera.$preview.sink { image in
            let at = now()
            if let image { log.record(\.preview, Scene.tag(image), at: at) }
        }
        defer { observation.cancel() }
        let receiver = try MJPEG(url: url)
        defer { receiver.shutdown() }
        let reader = Task.detached(priority: .userInitiated) {
            try receiver.read { bytes, at in
                log.record(\.obs, try AVC.jpegTag(bytes, height: height), at: at)
            }
        }
        let start = now() + 0.05
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05 + Double(AVC.steady + 4) / 30) {
            log.change { $0.blockedFrom = now() }
            usleep(400_000)
            log.change { $0.blockedUntil = now() }
        }
        try await AVC.transmit(frames, phone, sequence, log, start: start)
        sequence += frames.count
        try await Task.sleep(nanoseconds: 180_000_000)
        try await get("status", status: 200)
        try surface.verify(controller.preview)
        try check(controller.camera.codec == "H.264" && controller.preview.map(Scene.tag) == frames.last?.id,
                  "Last predictive picture was not displayed.")
        try await clear()
        try surface.verify(nil)
        try await reader.value
        let results = log.snapshot()
        let sent = Dictionary(uniqueKeysWithValues: results.sent.map { ($0.id, $0.seconds) })
        let count = AVC.steady
        let rate = Double(count-1) / (results.sent[count-1].seconds - results.sent[0].seconds)
        let size = frames.prefix(count).reduce(0) { $0 + $1.bytes.count }
        print("\(height)p AVC \(count) pictures at \(String(format: "%.1f", rate)) Hz, \(size * 8 * 30 / count / 1000) kb/s")
        for (name, arrivals) in [("preview", results.preview), ("layer", results.layer), ("OBS", results.obs)] {
            let metrics = Metrics(arrivals, sent, count)
            print("  \(name) \(metrics.description)")
            try check(arrivals.allSatisfy { sent[$0.id] != nil } &&
                      zip(arrivals, arrivals.dropFirst()).allSatisfy { $0.id < $1.id },
                      "Corrupt or reordered \(name) frames.")
            try check(metrics.rate >= 20 && percentile(metrics.latency, 0.95) < 0.18,
                      "\(name) AVC delivery regressed.")
        }
        try check(rate > 27 && results.sent.count == results.receipt.count, "AVC fixture did not sustain 30 Hz.")
        print("  panel counters received \(results.receivedFPS), preview \(results.displayedFPS) fps, layer \(results.dimensions)")
        try check(results.receivedFPS >= 24 && results.displayedFPS >= 18, "AVC rate counters stalled.")
        let blocked = results.obs.filter { $0.seconds >= results.blockedFrom && $0.seconds < results.blockedUntil }.count
        let recovery = results.preview.filter { $0.seconds >= results.blockedUntil }
        let late = recovery.filter { $0.seconds - (sent[$0.id] ?? 0) > 0.10 }.count
        let fresh = recovery.first { $0.seconds - (sent[$0.id] ?? 0) < 0.10 }
        let delay = (fresh?.seconds ?? .infinity) - results.blockedUntil
        print("  \(ms(results.blockedUntil-results.blockedFrom)) ms blocked: \(blocked) OBS, \(late) late, fresh after \(ms(delay)) ms")
        try check(results.blockedFrom > 0 && blocked >= 7 && late <= 1 && delay < 0.25,
                  "AVC stream stalled or replayed a preview backlog.")
        return VideoResult(packets: frames.map { $0.bytes.count }, timing: results)
    }

    func stopWhileBusy(_ frames: [Frame]) async throws {
        let surface = try LayerProbe(camera: controller.camera, log: Log(height: 540, frames: []))
        try await phone.post("video", sequence: next(), bytes: frames[0].bytes)
        try await expectFrame(1)
        try surface.verify(controller.preview)
        let batch = frames[1...4].reduce(into: Data()) { $0.append($1.bytes) }
        try await phone.post("video", sequence: next(), bytes: batch)
        close()
        try surface.verify(nil)
        try await Task.sleep(nanoseconds: 160_000_000)
        try surface.verify(nil)
        try check(controller.preview == nil && controller.camera.codec.isEmpty && controller.obs.isEmpty &&
                  controller.phase == .idle, "A pending picture survived Stop.")
    }
}

@main
private struct CameraVideoTests {
    @MainActor static func main() async {
        guard Q.executable("node") != nil else {
            print("Node.js is optional in minimal builds. Camera AVC checks skipped.")
            return
        }
        let connection = VideoConnection()
        do {
            defer { connection.close() }
            let small = try AVC.generate(height: 540), large = try AVC.generate(height: 720)
            try await connection.connect(firstFrame: small[0].bytes)
            try await connection.validate(small)
            let low = try await connection.run(small, height: 540)
            let high = try await connection.run(large, height: 720)
            if let path = ProcessInfo.processInfo.environment["QUANT_CAMERA_VIDEO_TRACE"] {
                try JSONEncoder().encode([low, high]).write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            try await connection.stopWhileBusy(small)
            try await connection.connect(firstFrame: small[0].bytes)
            try await connection.expectFrame(nil)
            try await connection.phone.post("video", sequence: connection.next(), bytes: small[0].bytes)
            try await connection.expectFrame(1)
            try await connection.phone.post("bye")
            try await CameraStreamTests.wait("session cleanup") { connection.controller.phase == .idle }
            try check(connection.controller.preview == nil && connection.controller.camera.codec.isEmpty,
                      "Remote disconnect left a camera frame.")
            print("Stop during decode, re-pair and remote disconnect OK.")
        } catch {
            print("Camera AVC checks failed. \(error.localizedDescription)")
            exit(1)
        }
    }
}
