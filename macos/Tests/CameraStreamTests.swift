// Measure arrivals, never the FPS reported by the sender. No camera, microphone,
// screen capture, on-screen window, external network or OBS installation needed.
// Build with Shared.swift and Bridge*.swift. -D ALPHA2_BASELINE runs the earlier
// published-preview API and reports its measurements without enforcing new targets.
// -D CAMERA_VIDEO_TESTS shares these helpers with CameraVideoTests.swift.
import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import ImageIO
import QuartzCore
import Security
import UniformTypeIdentifiers

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) * 1e-9 }

func check(_ condition: Bool, _ why: String) throws {
    if !condition { throw QError(why) }
}

func ms(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return 0 }
    let ordered = values.sorted()
    return ordered[max(0, Int(ceil(Double(ordered.count) * p)) - 1)]
}

struct Frame {
    let id: Int
    let bytes: Data
}

/// Pre-encode deterministic camera-like texture and motion. The center strip is
/// a 16-cell black-and-white pixel code, robust to JPEG and preview downscaling.
enum Scene {
    static func context(width: Int, height: Int) -> CGContext {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width*4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    }

    static func frames(height h: Int, count: Int) throws -> [Frame] {
        let w = h * 16 / 9
        let backdrop = context(width: w*2, height: h+48)
        let pixels = backdrop.data!.assumingMemoryBound(to: UInt8.self)
        var seed: UInt32 = 31337
        for y in 0..<backdrop.height {
            for x in 0..<backdrop.width {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let value = Int(seed >> 24) - 128
                let grain = value * (x < w ? 2 : 10) / 128
                let offset = 4 * (y * backdrop.width + x)
                pixels[offset] = UInt8(52 + (x / 4 + y / 16) % 148 + grain)
                pixels[offset+1] = UInt8(57 + (x / 12 + y / 4) % 145 + grain)
                pixels[offset+2] = UInt8(62 + (x / 8 + y / 8) % 136 + grain)
                pixels[offset+3] = 255
            }
        }
        let background = backdrop.makeImage()!
        let canvas = context(width: w, height: h)
        canvas.interpolationQuality = .none
        let properties = [kCGImageDestinationLossyCompressionQuality: 0.73] as CFDictionary
        return try (1...count).map { id in
            try autoreleasepool {
                let x = -Double(w/2) * (1 - cos(Double(id - 1) * 2 * .pi / 90))
                let y = -24 * (1 + cos(Double(id) * 0.09))
                canvas.draw(background, in: CGRect(x: x.rounded(), y: y.rounded(), width: Double(w*2), height: Double(h+48)))
                for lane in 0..<5 {
                    let center = (id * (lane + 7) + lane * 177) % w
                    canvas.setFillColor(red: 0.1 * CGFloat(lane), green: 0.76, blue: 0.4, alpha: 0.85)
                    canvas.fillEllipse(in: CGRect(x: center - 48, y: h * lane / 5 + 6, width: 96, height: 96))
                }
                for cell in 0..<16 {
                    let white = ((0xA000 | id) & (1 << cell)) != 0
                    canvas.setFillColor(gray: white ? 1 : 0, alpha: 1)
                    canvas.fill(CGRect(x: cell*w/16, y: h/2 - 20, width: w/16, height: 40))
                }
                let data = NSMutableData()
                let writer = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
                CGImageDestinationAddImage(writer, canvas.makeImage()!, properties)
                try check(CGImageDestinationFinalize(writer) && (10_000...630_000).contains(data.length), "Bad synthetic JPEG.")
                return Frame(id: id, bytes: data as Data)
            }
        }
    }

    static func tag(_ image: CGImage) -> Int {
        let band = CGRect(x: 0, y: image.height / 2 - 1, width: image.width, height: 2)
        guard let strip = image.cropping(to: band) else { return -1 }
        var pixels = [UInt8](repeating: 0, count: 16)
        pixels.withUnsafeMutableBytes { bytes in
            let ctx = CGContext(data: bytes.baseAddress!, width: 16, height: 1, bitsPerComponent: 8, bytesPerRow: 16,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            ctx.interpolationQuality = .none
            ctx.draw(strip, in: CGRect(x: 0, y: 0, width: 16, height: 1))
        }
        var value = 0
        for (i, pixel) in pixels.enumerated() where pixel > 127 { value |= 1 << i }
        return value & 0xF000 == 0xA000 ? value & 0xFFF : -1
    }
}

struct Arrival: Codable {
    let id: Int
    let seconds: Double
}

struct Timeline: Codable {
    var height: Int
    var jpegBytes: [Int]
    var sent: [Arrival] = []
    var receipt: [Arrival] = []
    var obs: [Arrival] = []
    var preview: [Arrival] = []
    var layer: [Arrival] = []
    var dimensions = ""
    var rateSampleID = 0
    var receivedFPS = 0
    var displayedFPS = 0
    var blockedFrom = 0.0
    var blockedUntil = 0.0
}

final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Timeline
    init(height: Int, frames: [Frame]) { data = Timeline(height: height, jpegBytes: frames.map { $0.bytes.count }) }
    func change(_ update: (inout Timeline) -> Void) { lock.withLock { update(&data) } }
    func snapshot() -> Timeline { lock.withLock { data } }
    func record(_ stream: WritableKeyPath<Timeline, [Arrival]>, _ id: Int, at: Double = now()) {
        change { $0[keyPath: stream].append(Arrival(id: id, seconds: at)) }
    }
}

// Keep both sides of the test on loopback. Only the ephemeral certificate
// fingerprint supplied through the child pipe is trusted for this session.
private final class CameraTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let fingerprint: String
    init(_ fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == BridgeLAN.loopback, let trust = space.serverTrust,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let cert = chain.first,
              SHA256.hash(data: SecCertificateCopyData(cert) as Data).map({ String(format: "%02X", $0) })
                  .joined(separator: ":") == fingerprint,
              SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class Phone: @unchecked Sendable {
    let base: URL
    let origin: String
    let session: URLSession

    init(_ address: String, pin: String) throws {
        guard let url = URL(string: address), url.scheme == "https", url.host == "127.0.0.1", let port = url.port else {
            throw QError("Expected loopback pairing.")
        }
        base = url
        origin = "https://127.0.0.1:\(port)"
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 6
        session = URLSession(configuration: config, delegate: CameraTLS(pin), delegateQueue: nil)
    }

    @discardableResult
    func post(_ action: String, sequence: Int = 0, bytes: Data? = nil) async throws -> Data {
        try await request(action, sequence: sequence, bytes: bytes).body
    }

    @discardableResult
    func request(_ action: String, sequence: Int, bytes: Data? = nil, previous: Int? = nil,
                 expecting: [Int] = [200]) async throws -> (status: Int, body: Data) {
        var request = URLRequest(url: base.appendingPathComponent(action))
        request.httpMethod = "POST"
        request.httpBody = bytes
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue(String(repeating: "d", count: 32), forHTTPHeaderField: "X-QUANT")
        if sequence > 0 { request.setValue(String(sequence), forHTTPHeaderField: "X-Sequence") }
        if let previous { request.setValue(String(previous), forHTTPHeaderField: "X-Previous") }
        if bytes != nil {
            request.setValue(action == "video" ? "application/octet-stream" : "image/jpeg",
                             forHTTPHeaderField: "Content-Type")
        }
        let (body, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        try check(expecting.contains(status), "Unexpected \(action) #\(sequence) status \(status), expected \(expecting).")
        return (status, body)
    }

    private func available(_ slots: DispatchSemaphore) -> Bool { slots.wait(timeout: .now()) == .success }

    // Independent of the main actor. Match the phone's three-upload ceiling.
    func transmit(_ frames: [Frame], start: Double, log: Log) async throws {
        let slots = DispatchSemaphore(value: 3)
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for frame in frames {
                let target = start + Double(frame.id - 1) / 30
                let wait = target - now()
                if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
                guard now() - target < 1 / 30.0, available(slots) else { continue }
                tasks.addTask { [self] in
                    defer { slots.signal() }
                    log.record(\.sent, frame.id)
                    try await post("put", sequence: frame.id, bytes: frame.bytes)
                    log.record(\.receipt, frame.id)
                }
            }
            try await tasks.waitForAll()
        }
    }
}

/// A real HTTP/1.0 request makes the MJPEG body directly readable (no HTTP
/// chunk framing). A separate client reads the headers only and then stalls.
final class MJPEG: @unchecked Sendable {
    private let fd: Int32
    private var buffer = Data()
    private var scratch = [UInt8](repeating: 0, count: 65_536)
    private let separator = Data("\r\n\r\n".utf8)

    init(url: URL, stalled: Bool = false) throws {
        guard url.host == "127.0.0.1", url.scheme == "http", let port = url.port else { throw QError("Invalid OBS endpoint.") }
        fd = socket(AF_INET, SOCK_STREAM, 0)
        try check(fd >= 0, "Could not create OBS socket.")
        var one: Int32 = 1, size: Int32 = 4096
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        if stalled { setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(port).bigEndian
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try check(result == 0, "OBS socket failed to connect.")
        let request = "GET \(url.path)/stream HTTP/1.0\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
        try check(request.withCString { Darwin.write(fd, $0, request.utf8.count) } == request.utf8.count, "OBS request failed.")
        let response = try header() ?? ""
        try check(response.contains(" 200 ") && response.lowercased().contains("multipart/x-mixed-replace")
                && !response.lowercased().contains("transfer-encoding: chunked"), "Unexpected MJPEG headers.")
    }

    deinit { Darwin.close(fd) }
    func shutdown() { _ = Darwin.shutdown(fd, SHUT_RDWR) }
    func waitingBytes() -> Int {
        var probe = [UInt8](repeating: 0, count: 8192)
        return recv(fd, &probe, probe.count, MSG_PEEK | MSG_DONTWAIT)
    }

    private func fill() throws -> Bool {
        let read = Darwin.read(fd, &scratch, scratch.count)
        try check(read >= 0, "Timed out reading the OBS stream.")
        if read > 0 { buffer.append(contentsOf: scratch.prefix(read)) }
        return read > 0
    }

    private func header() throws -> String? {
        while true {
            if let range = buffer.range(of: separator) {
                let header = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                buffer.removeSubrange(..<range.upperBound)
                return header
            }
            try check(buffer.count < 4096, "Invalid MJPEG header.")
            if try !fill() {
                try check(buffer.isEmpty, "Truncated MJPEG header.")
                return nil
            }
        }
    }

    func read(frames: [Frame], log: Log) throws {
        // Exact bytes must survive forwarding, so this also validates each ID.
        let expected = Dictionary(uniqueKeysWithValues: frames.map { ($0.bytes, $0.id) })
        try read { image, at in
            guard let id = expected[image] else { throw QError("OBS corruption or unexpected JPEG.") }
            log.record(\.obs, id, at: at)
        }
    }

    func read(_ consume: (Data, Double) throws -> Void) throws {
        while let part = try header() {
            guard part.hasPrefix("--quantframe"), part.contains("image/jpeg"),
                  let field = part.components(separatedBy: "Content-Length: ").last,
                  let length = Int(field.components(separatedBy: "\r\n")[0]), (1...640_000).contains(length) else {
                throw QError("Bad MJPEG part header.")
            }
            while buffer.count < length + 2 {
                try check(try fill(), "Incomplete OBS JPEG.")
            }
            let at = now()
            try consume(buffer.prefix(length), at)
            buffer.removeFirst(length + 2)
        }
    }
}

#if !ALPHA2_BASELINE
/// Drive the production view offscreen, with no window. The 60 Hz pull
/// measures CALayer contents delivery, not physical monitor presentation.
@MainActor
final class LayerProbe {
    let view = BridgePreviewView(frame: NSRect(x: 0, y: 0, width: 480, height: 270))
    private let camera: BridgeCameraFeed
    private let log: Log
    private var last: CGImage?
    private var timer: Task<Void, Never>?

    init(camera: BridgeCameraFeed, log: Log) throws {
        self.camera = camera
        self.log = log
        view.bind(camera)
        try check(view.wantsUpdateLayer && view.layer?.bounds == view.bounds && view.layer?.contentsGravity == .resizeAspect,
                  "Preview layer is not ready for aspect-fit rendering.")
        timer = Task { [weak self] in
            var target = now()
            while !Task.isCancelled {
                self?.tick()
                target = max(now(), target + 1.0 / 60)
                try? await Task.sleep(nanoseconds: UInt64(max(0, target-now()) * 1e9))
            }
        }
    }

    deinit { timer?.cancel() }

    func tick() {
        view.updateLayer()
        guard let contents = view.layer?.contents else { last = nil; return }
        let image = contents as! CGImage
        guard image !== last else { return }
        last = image
        let arrival = Arrival(id: Scene.tag(image), seconds: now())
        log.change {
            $0.layer.append(arrival)
            $0.dimensions = "\(image.width)×\(image.height)"
            if $0.rateSampleID == 0 && (75...90).contains(arrival.id) {
                $0.rateSampleID = arrival.id
                $0.receivedFPS = camera.incoming
                $0.displayedFPS = camera.displayed.value(at: CACurrentMediaTime()) ?? 0
            }
        }
    }

    func verify(_ expected: CGImage?) throws {
        tick()
        try check(last === expected && (view.layer?.animationKeys() ?? []).isEmpty,
                  "Layer displayed an obsolete frame or an unexpected animation.")
        if expected == nil {
            try check(camera.incoming == 0 && camera.displayed.value(at: CACurrentMediaTime()) == nil,
                      "Frame counters were not reset by clear.")
        }
    }
}
#endif

struct Metrics {
    let count: Int
    let latency: [Double]
    let gaps: [Double]
    let rate: Double

    init(_ records: [Arrival], _ sent: [Int: Double], _ frames: Int) {
        let normal = records.filter { $0.id <= frames }
        count = normal.count
        rate = Double(normal.count) * 30 / Double(frames)
        latency = normal.map { $0.seconds - (sent[$0.id] ?? 0) }
        gaps = zip(normal, normal.dropFirst()).map { $1.seconds - $0.seconds }
    }

    var description: String {
        "\(count) (\(String(format: "%.1f", rate)) fps), age p50/p95 \(ms(percentile(latency,0.5)))/\(ms(percentile(latency,0.95))) ms, gap p95/max \(ms(percentile(gaps,0.95)))/\(ms(gaps.max() ?? 0)) ms"
    }
}

#if !CAMERA_VIDEO_TESTS
@main
#endif
struct CameraStreamTests {
    static let normal = 90, total = 144
    static let blockDuration: useconds_t = 530_000

    @MainActor static func wait(_ label: String, _ test: () -> Bool) async throws {
        let deadline = now() + 6
        while !test() {
            if now() >= deadline { throw QError("Timed out waiting for \(label).") }
            try await Task.sleep(nanoseconds: 8_000_000)
        }
    }

    @MainActor static func measure(height: Int) async throws -> Timeline {
        let frames = try await Task.detached { try Scene.frames(height: height, count: total + 1) }.value
        let log = Log(height: height, frames: frames)
        let controller = BridgeSession()
        defer { controller.stop() }
        controller.start(BridgeSelection(mode: "wificam", ip: "127.0.0.1", display: 0, route: 0, typing: false))
        try await wait("pairing URL") { controller.phase != .preparing }
        guard controller.phase == .scanning, let url = URL(string: controller.obs) else { throw QError(controller.message) }
        let phone = try Phone(controller.address, pin: controller.fingerprint)
        defer { phone.session.invalidateAndCancel() }
        let code = try await phone.post("pair")
        try await wait("approval") { controller.phase == .confirming }
        try check(code == Data(controller.code.utf8), "Pairing mismatch.")
        controller.approve()
        try await wait("connection") { controller.phase == .connected }
        #if ALPHA2_BASELINE
        let previews = controller.$preview
        #else
        let previews = controller.camera.$preview
        let surface = try LayerProbe(camera: controller.camera, log: log)
        #endif
        let observation = previews.sink { image in
            let time = now()
            if let image { log.record(\.preview, Scene.tag(image), at: time) }
        }
        defer { observation.cancel() }
        let stalled = try MJPEG(url: url, stalled: true)
        let receiver = try MJPEG(url: url)
        defer { receiver.shutdown(); stalled.shutdown() }
        let reader = Task.detached(priority: .userInitiated) { try receiver.read(frames: frames, log: log) }
        let start = now() + 0.1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1 + Double(normal + 6) / 30.0) {
            log.change { $0.blockedFrom = now() }
            usleep(blockDuration)
            log.change { $0.blockedUntil = now() }
        }
        try await phone.transmit(Array(frames.prefix(total)), start: start, log: log)
        try await Task.sleep(nanoseconds: 180_000_000)
        try check(stalled.waitingBytes() > 0, "Second MJPEG client received no bytes.")
        #if !ALPHA2_BASELINE
        try surface.verify(controller.preview)
        #endif
        try await phone.post("clear", sequence: total + 1)
        try await wait("cleared preview") { controller.preview == nil }
        try await reader.value
        stalled.shutdown()
        #if !ALPHA2_BASELINE
        try surface.verify(nil)
        #endif
        let measured = log.snapshot()
        try await phone.post("put", sequence: total, bytes: frames[total - 1].bytes)
        try await Task.sleep(nanoseconds: 130_000_000)
        try check(controller.preview == nil && log.snapshot().preview.count == measured.preview.count, "Late JPEG resurrected the preview.")
        let next = try MJPEG(url: url)
        defer { next.shutdown() }
        let nextReader = Task.detached(priority: .userInitiated) { try next.read(frames: frames, log: log) }
        try await phone.post("put", sequence: total + 2, bytes: frames[total].bytes)
        try await wait("preview restart") { controller.preview != nil }
        try check(Scene.tag(controller.preview!) == frames[total].id, "Wrong JPEG after restart.")
        #if !ALPHA2_BASELINE
        try await phone.post("clear", sequence: total + 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        try check(controller.preview.map(Scene.tag) == frames[total].id, "Delayed clear erased the newer frame.")
        try check(controller.camera.incoming == 0 && controller.camera.displayed.value(at: CACurrentMediaTime()) == nil,
                  "Restart reused FPS from the previous stream.")
        try surface.verify(controller.preview)
        #endif
        try await phone.post("clear", sequence: total + 3)
        try await wait("second clear") { controller.preview == nil }
        try await nextReader.value
        #if !ALPHA2_BASELINE
        try surface.verify(nil)
        #endif
        try check(log.snapshot().obs.dropFirst(measured.obs.count).map(\.id) == [frames[total].id], "OBS restart failed.")
        try await phone.post("bye")
        try await wait("session cleanup") { controller.phase == .idle }
        return measured
    }

    static func report(_ t: Timeline) throws {
        let sent = Dictionary(uniqueKeysWithValues: t.sent.map { ($0.id, $0.seconds) })
        let first = t.sent.prefix { $0.id <= normal }
        let senderFPS = Double(first.count - 1) / max(0.001, (first.last?.seconds ?? 0) - (first.first?.seconds ?? 0))
        let preview = Metrics(t.preview, sent, normal), obs = Metrics(t.obs, sent, normal)
        let upload = Metrics(t.receipt, sent, normal)
        let blockedOBS = t.obs.filter { $0.seconds >= t.blockedFrom && $0.seconds <= t.blockedUntil }.count
        let recovery = t.preview.filter { $0.seconds >= t.blockedUntil }
        let late = recovery.filter { $0.seconds - (sent[$0.id] ?? 0) > 0.100 }.count
        let age = recovery.first.map { $0.seconds - (sent[$0.id] ?? 0) } ?? 999
        let fresh = recovery.first { $0.seconds - (sent[$0.id] ?? 0) < 0.1 }.map { $0.seconds - t.blockedUntil } ?? 999
        let sizes = t.jpegBytes
        print("\(t.height)p JPEG \(sizes.min()!/1024)–\(sizes.max()!/1024) KiB, \(first.count)/\(normal) uploads @ \(String(format:"%.1f",senderFPS)) Hz, ACK p95 \(ms(percentile(upload.latency,0.95))) ms")
        print("  preview \(preview.description)\n  OBS     \(obs.description)")
        print("  \(ms(t.blockedUntil-t.blockedFrom)) ms blocked: \(blockedOBS) OBS, first preview age \(ms(age)) ms, >100 ms old \(late), fresh after \(ms(fresh)) ms. Stalled reader, clear, replay protection, restart OK.")
        #if !ALPHA2_BASELINE
        let layer = Metrics(t.layer, sent, normal)
        print("  offscreen layer \(t.dimensions) \(layer.description)")
        print("  panel counters at frame \(t.rateSampleID): received \(t.receivedFPS) fps, preview \(t.displayedFPS) fps")
        #endif
        fflush(stdout)
        try check(t.sent.count == t.receipt.count && t.blockedFrom > 0, "Missing upload ACK or no main-queue test.")
        for records in [t.obs, t.preview, t.layer] {
            try check(records.allSatisfy { sent[$0.id] != nil }, "Invalid frame tag.")
            try check(zip(records, records.dropFirst()).allSatisfy { $0.id < $1.id }, "Frame order regressed.")
        }
        #if !ALPHA2_BASELINE
        try check(first.count >= 84 && senderFPS > 27, "The fixture host did not sustain the required input rate.")
        try check(obs.rate >= 25 && blockedOBS >= 9, "OBS did not keep up during preview load.")
        try check(preview.rate >= 20 && percentile(preview.latency,0.95) < 0.15, "Preview rate or latency regressed.")
        try check(layer.rate >= 19 && percentile(layer.latency,0.95) < 0.18, "Offscreen layer delivery regressed.")
        // Check the two panel rates against independently recorded arrivals for
        // the same 1.5 s window. OBS receives the original input on loopback.
        for (arrivals, displayed) in [(t.layer, t.displayedFPS), (t.obs, t.receivedFPS)] {
            guard let end = arrivals.last(where: { $0.id <= t.rateSampleID }) else { throw QError("No FPS sample.") }
            let window = arrivals.filter { $0.seconds <= end.seconds && $0.seconds >= end.seconds - 1.5 }
            let measured = Double(window.count - 1) / max(0.001, end.seconds - window[0].seconds)
            try check(displayed > 0 && abs(measured - Double(displayed)) <= 3, "Panel FPS did not match delivered frames.")
        }
        try check(fresh < 0.25 && late <= 1, "The main queue replayed stale preview frames.")
        #endif
    }

    @MainActor static func main() async {
        guard Q.executable("node") != nil else {
            print("Node.js is optional in minimal builds. Camera throughput checks skipped.")
            return
        }
        do {
            var results = [Timeline]()
            for height in [540, 720] {
                let metrics = try await measure(height: height)
                results.append(metrics)
                if let path = ProcessInfo.processInfo.environment["QUANT_CAMERA_TRACE"] {
                    try JSONEncoder().encode(results).write(to: URL(fileURLWithPath: path), options: .atomic)
                }
                try report(metrics)
            }
        } catch {
            print("Camera stream checks failed. \(error.localizedDescription)")
            exit(1)
        }
    }
}
