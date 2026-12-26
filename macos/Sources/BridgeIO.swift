import AppKit
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import ImageIO

/// Only active private IPv4 LAN addresses are candidates. Never bind a wildcard.
struct BridgeLAN: Identifiable {
    let name: String
    let id: String

    // Local diagnostics never need a LAN listener. The UI lists only active
    // LAN addresses and a loopback session can only pair with its own host.
    static let loopback = "127.0.0.1"

    static func isPrivate(_ ip: String) -> Bool {
        var address = in_addr()
        guard !ip.utf8.contains(0), inet_pton(AF_INET, ip, &address) == 1 else { return false }
        let bits = UInt32(bigEndian: address.s_addr)
        return bits >> 24 == 10 || bits >> 20 == 0xac1 || bits >> 16 == 0xc0a8
    }

    static func list() -> [BridgeLAN] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return [] }
        defer { freeifaddrs(head) }
        var result: [BridgeLAN] = []
        for pointer in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let item = pointer.pointee
            guard let address = item.ifa_addr, address.pointee.sa_family == AF_INET,
                  item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: buffer)
            if isPrivate(ip), !result.contains(where: { $0.id == ip }) {
                result.append(BridgeLAN(name: String(cString: item.ifa_name), id: ip))
            }
        }
        return result.sorted {
            if $0.name.hasPrefix("en") != $1.name.hasPrefix("en") { return $0.name.hasPrefix("en") }
            return $0.name < $1.name
        }
    }
}

struct BridgeInput: Decodable {
    let k: String
    let x: Int?
    let y: Int?
    let text: String?
}

struct BridgeSpeakerReport: Decodable, Equatable {
    enum State: String, Decodable {
        case starting, waiting, silent, playing, interrupted, failed, stopped
    }
    let state: State
    let peak: Int
    let bufferMs: Int
    let seq: Int

    var valid: Bool {
        (0...100).contains(peak) && (0...1000).contains(bufferMs) && (1...2_147_483_647).contains(seq)
    }
}

enum BridgeJPEGReason: String {
    case api, setup, profile, startup, input, encoder, output, bitstream
    case timeout, stalled, slow, network, decoder, order, transport, `extension`

    var message: String {
        switch self {
        case .api: return "This browser does not expose the video encoding APIs."
        case .setup: return "The phone could not set up H.264 in time."
        case .profile: return "The browser does not support the requested H.264 profile."
        case .startup: return "The phone could not start the H.264 encoder."
        case .input: return "The encoder could not read the camera frame."
        case .encoder: return "The phone’s H.264 encoder stopped."
        case .output: return "The encoder returned an invalid or oversized frame."
        case .bitstream: return "The phone sent an incompatible H.264 format."
        case .timeout: return "The first H.264 frame took too long."
        case .stalled: return "The H.264 encoder stopped responding."
        case .slow: return "H.264 encoding was too slow on this phone."
        case .network: return "Video uploads took too long. Try a stronger Wi-Fi signal."
        case .decoder: return "The Mac could not decode this H.264 stream."
        case .order: return "Video packets arrived too far out of order."
        case .transport: return "The H.264 connection was interrupted."
        case .extension: return "This copy of the app is missing its H.264 camera script."
        }
    }
}

enum BridgeEvent {
    case ticket(String, String, String, CGImage?)
    case pair(String, String)
    case ready, clear, closed, mirror(UInt32)
    case image(CGImage, Int), video(CGImage, Int), snapshot(UInt32)
    case jpegReason(BridgeJPEGReason)
    case speaker(BridgeSpeakerReport)
    case pcm(Data)
    case input(BridgeInput)
    case failure(String)
}

enum BridgeProtocol {
    /// The short-lived private key is piped directly to Node, never written to disk or arguments.
    static func identity(for ip: String) throws -> (cert: String, key: String) {
        guard ip == BridgeLAN.loopback || BridgeLAN.isPrivate(ip) else { throw QError("Choose a private LAN address.") }
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.environment = [:]
        process.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                             "-sha256", "-subj", "/CN=QUANT", "-addext", "subjectAltName=IP:\(ip)",
                             "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "extendedKeyUsage=serverAuth",
                             "-keyout", "/dev/stdout", "-out", "/dev/stdout"]
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let pem = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0, let split = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              pem[..<split.lowerBound].contains("PRIVATE KEY-----") else {
            throw QError("Could not create the temporary HTTPS certificate.")
        }
        return (String(pem[split.lowerBound...]), String(pem[..<split.lowerBound]))
    }

    static func mobilePage(_ html: String, mode: String, typing: Bool) -> String {
        var page = html.replacingOccurrences(of: #"\bPC\b"#, with: "Mac", options: .regularExpression)
            .replacingOccurrences(of: "Virtual Microphone", with: "Phone Microphone")
            .replacingOccurrences(of: "Virtual Display", with: "Mirror Display")
        if mode == "speaker" {
            page = page.replacingOccurrences(of: "__SPEAKER_STATUS__", with: "1")
        }

        // The upstream page doesn't have a separate permission for editing keys.
        // Match the visible controls to the Mac's per-session input allowlist.
        if mode == "touchpad", !typing {
            let css = "#touchpad .row:nth-of-type(n+4), #type, #typeSend { display:none!important }"
            page = page.replacingOccurrences(of: "</style>", with: css + "</style>")
        } else if mode == "touchpad" {
            // BridgeAction accepts a single printable line. Preserve rejected
            // text so the user can edit it instead of silently discarding it.
            page = page.replacingOccurrences(
                of: "el('typeSend').onclick=()=>{input('text',{text:el('type').value});el('type').value=''};",
                with: #"""
                el('typeSend').onclick=async()=>{
                  const field=el('type'),text=field.value;
                  if(!alive||!text)return;
                  if(text.length>400||/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(text)){
                    statusLine('Use one line of up to 400 characters without control characters.');
                    return
                  }
                  await input('text',{text});
                  if(!alive)return;
                  if(field.value===text)field.value='';
                  statusLine('Connected · Keep this page open.')
                };
                """#)
        }
        return page
    }

    static func qr(_ value: String) -> CGImage? {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(value.utf8)
        generator.correctionLevel = "M"
        guard let image = generator.outputImage, image.extent.width > 0 else { return nil }
        let scale = max(1, floor(178 / image.extent.width)) * 2
        let scaled = image.samplingNearest().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }

    static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= 640_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, (1...1280).contains(w),
              let h = props[kCGImagePropertyPixelHeight] as? Int, (1...1280).contains(h) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 540
        ] as CFDictionary)
    }

    private struct Reply: Decodable {
        let url: String?, obs: String?, fingerprint: String?
        let pair: String?, ip: String?, ready: Bool?, clear: Bool?, snapshot: UInt32?, mirror: UInt32?
        let jpeg: Data?, fps: Int?, pcm: Data?, input: BridgeInput?, jpegReason: String?
        let speaker: BridgeSpeakerReport?
    }

    static func event(_ line: Data, mode: String, ip: String) -> BridgeEvent? {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { return nil }
        if let address = reply.url, let fingerprint = reply.fingerprint {
            guard address.hasPrefix("https://\(ip):"), address.utf8.count < 150,
                  let url = URL(string: address), url.host == ip, url.port != nil else { return nil }
            let obs = reply.obs ?? ""
            if mode == "wificam" {
                guard let browser = URL(string: obs), browser.scheme == "http", browser.host == BridgeLAN.loopback,
                      browser.port != nil, browser.user == nil, browser.password == nil else { return nil }
            }
            return .ticket(address, obs, fingerprint, qr(address))
        }
        if let code = reply.pair, let peer = reply.ip,
           code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) {
            guard ip == BridgeLAN.loopback ? peer == ip : BridgeLAN.isPrivate(peer) else {
                return .failure("The phone must be on your private network.")
            }
            return .pair(code, peer)
        }
        if reply.ready == true { return .ready }
        switch mode {
        case "speaker":
            if let report = reply.speaker, report.valid { return .speaker(report) }
        case "second":
            if let generation = reply.mirror { return .mirror(generation) }
        case "wificam":
            if reply.clear == true { return .clear }
            if let raw = reply.jpegReason, let reason = BridgeJPEGReason(rawValue: raw) { return .jpegReason(reason) }
            if let session = reply.snapshot { return .snapshot(session) }
            if let jpeg = reply.jpeg, let image = thumbnail(jpeg) { return .image(image, reply.fps ?? 0) }
        case "wifimic":
            if let data = reply.pcm, !data.isEmpty, data.count <= 16_384, data.count.isMultiple(of: 2) {
                return .pcm(data)
            }
        case "touchpad":
            if let input = reply.input { return .input(input) }
        default: break
        }
        return nil
    }

    /// FileHandle.read(upToCount:) can wait for an entire block on a macOS
    /// pipe. A single POSIX read delivers even a short pairing line immediately.
    static func lines(from source: FileHandle, image: ((Data, Int) -> Void)? = nil,
                      video: ((BridgeVideoPacket) -> Void)? = nil, receive: (Data) -> Void) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let size = Darwin.read(source.fileDescriptor, &chunk, chunk.count)
            if size < 0 && errno == EINTR { continue }
            guard size > 0 else { return }
            buffer.append(contentsOf: chunk.prefix(size))
            while let first = buffer.first {
                let start = buffer.startIndex
                if first <= 6 {
                    // One kind byte, a 24-bit payload size and fps. AVC adds
                    // a session number so a delayed OBS reply cannot cross Stop.
                    let header = first == 0 ? 5 : 9
                    guard buffer.count >= header else { break }
                    let length = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) & 0x00ff_ffff) }
                    guard (4...640_000).contains(length) else { return }
                    guard buffer.count >= header + length else { break }
                    let fps = Int(buffer[start + 4])
                    autoreleasepool {
                        let bytes = buffer.subdata(in: start+header..<start+header+length)
                        if first == 0 {
                            image?(bytes, fps)
                        } else if (first & 3) == 1 || (first & 3) == 2 {
                            let session = buffer.withUnsafeBytes {
                                UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 5, as: UInt32.self))
                            }
                            video?(BridgeVideoPacket(data: bytes, fps: fps, session: session,
                                                     key: first & 3 == 1, viewer: first & 4 != 0))
                        }
                    }
                    buffer.removeFirst(header + length)
                } else {
                    guard let end = buffer.firstIndex(of: 10) else {
                        if buffer.count > 1_048_576 { return }
                        break
                    }
                    guard end - start <= 1_048_576 else { return }
                    autoreleasepool { receive(buffer.subdata(in: start..<end)) }
                    buffer.removeFirst(end - start + 1)
                }
            }
        }
    }
}

/// One short-lived Node child for the chosen mode. The upstream script exits
/// on stdin EOF, disconnection, inactivity, or the two-hour session limit.
final class BridgeLink: @unchecked Sendable {
    private let writer = DispatchQueue(label: "quant.bridge.write", qos: .userInitiated)
    private let outgoing = DispatchSemaphore(value: 3)
    private let incoming = DispatchSemaphore(value: 8)
    private let lock = NSLock()
    private let input = Pipe()
    private var child: Process?
    private var stopped = false
    private var microphone: (@Sendable (Data) -> Void)?
    private var lastSound = Date.distantPast
    private var latestScreenFrame: String?
    private var pendingImage: BridgeEvent?
    private var cameraGeneration = 0
    private let receive: @MainActor (BridgeEvent) -> Void

    init(receive: @escaping @MainActor (BridgeEvent) -> Void) {
        self.receive = receive
    }

    var receivedAt: Date { lock.withLock { lastSound } }

    // Audio has its own render queue. A drag or resize on the main thread
    // must not postpone speech and then replay old packets in a burst.
    func routeMicrophone(_ sink: @escaping @Sendable (Data) -> Void) {
        lock.withLock {
            if !stopped { microphone = sink }
        }
    }

    func start(mode: String, ip: String, typing: Bool) {
        writer.async { [self] in
            do {
                guard ["wificam", "wifimic", "speaker", "touchpad", "second"].contains(mode),
                      ip == BridgeLAN.loopback || BridgeLAN.list().contains(where: { $0.id == ip }) else {
                    throw QError("This network address is unavailable. Refresh and try again.")
                }
                guard let node = Q.executable("node") else { throw QError("Node.js is missing. Check Tools in Settings.") }
                guard let ui = Bundle.main.resourceURL?.appendingPathComponent("ui") else {
                    throw QError("The bundled phone page is missing.")
                }
                var html = try String(contentsOf: ui.appendingPathComponent("mobile.html"), encoding: .utf8)
                let extensions = ["wificam": "mac-camera.js", "second": "mac-mirror.js"]
                if let name = extensions[mode],
                   let script = try? String(contentsOf: ui.appendingPathComponent(name), encoding: .utf8) {
                    html = html.replacingOccurrences(of: "</script>", with: "\n" + script + "\n</script>")
                }
                let tls = try BridgeProtocol.identity(for: ip)
                let config: [String: Any] = ["mode": mode, "ip": ip, "cert": tls.cert, "key": tls.key,
                                            "binaryPreview": mode == "wificam", "videoMirror": mode == "second",
                                            "shortAudio": mode == "speaker",
                                            "cameraExtensionMissing": mode == "wificam" && !html.contains("function startVideoUpload("),
                                            "en": true, "html": BridgeProtocol.mobilePage(html, mode: mode, typing: typing)]
                var line = try JSONSerialization.data(withJSONObject: config)
                line.append(10)
                let process = Process(), output = Pipe()
                process.executableURL = node
                process.arguments = [ui.appendingPathComponent("bridge.cjs").path]
                process.environment = ["PATH": "/usr/bin:/bin"]
                process.standardOutput = output
                process.standardInput = input
                process.standardError = FileHandle.nullDevice
                _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                try lock.withLock {
                    guard !stopped else { throw CancellationError() }
                    try process.run()
                    child = process
                }
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    read(output.fileHandleForReading, mode: mode, ip: ip)
                }
                try input.fileHandleForWriting.write(contentsOf: line)
            } catch {
                post(.failure(error.localizedDescription))
            }
        }
    }

    private func read(_ source: FileHandle, mode: String, ip: String) {
        let decoder = mode == "wificam" ? BridgeVideoReceiver() : nil
        BridgeProtocol.lines(from: source, image: { [self] data, fps in
            if let decoder, let frame = BridgeProtocol.thumbnail(data) {
                decoder.reset()
                post(.image(frame, fps))
            }
        }, video: { [self] packet in
            decoder?.receive(packet, preview: { post(.video($0, packet.fps)) }, send: send)
        }) { line in
            guard let event = BridgeProtocol.event(line, mode: mode, ip: ip) else { return }
            if case .pcm(let bytes) = event {
                let sink = lock.withLock {
                    lastSound = Date()
                    return microphone
                }
                if let sink {
                    sink(bytes)
                    return
                }
            }
            if case .snapshot(let session) = event {
                decoder?.snapshot(session, send: send)
                return
            }
            if case .clear = event { decoder?.reset() }
            post(event)
        }
        post(.closed)
    }

    private func post(_ event: BridgeEvent) {
        let streaming: Bool
        switch event {
        case .image, .video:
            // Redraw the most recent image after a busy UI frame. Do not
            // replay a FIFO of obsolete frames or delay Stop behind them.
            let ticket: Int? = lock.withLock {
                guard !stopped else { return nil }
                let shouldSchedule = pendingImage == nil
                pendingImage = event
                return shouldSchedule ? cameraGeneration : nil
            }
            guard let ticket else { return }
            DispatchQueue.main.async { [self] in
                let latest: BridgeEvent? = lock.withLock {
                    guard !stopped, ticket == cameraGeneration else { return nil }
                    defer { pendingImage = nil }
                    return pendingImage
                }
                if let latest { receive(latest) }
            }
            return
        case .clear:
            lock.withLock { pendingImage = nil; cameraGeneration &+= 1 }
            streaming = false
        case .pcm, .input, .speaker: streaming = true
        default: streaming = false
        }
        if streaming, incoming.wait(timeout: .now()) != .success { return }
        DispatchQueue.main.async { [self] in
            defer { if streaming { incoming.signal() } }
            guard !lock.withLock({ stopped }) else { return }
            receive(event)
        }
    }

    func send(_ field: String, value: String) {
        if field == "frame" || field == "obsFrame" {
            // At most one screen image can wait behind a blocked pipe write.
            let schedule = lock.withLock {
                guard !stopped else { return false }
                let needsWriter = latestScreenFrame == nil
                latestScreenFrame = value
                return needsWriter
            }
            guard schedule else { return }
            writer.async { [self] in
                let latest = lock.withLock {
                    defer { latestScreenFrame = nil }
                    return stopped ? nil : latestScreenFrame
                }
                if let latest { write(field, value: latest) }
            }
            return
        }
        if field == "mirrorError" || field == "videoError" {
            writer.async { [self] in
                guard !lock.withLock({ stopped }) else { return }
                write(field, value: value)
            }
        } else {
            _ = enqueue(field, value: value)
        }
    }

    /// Predictive formats must start again with a key if a write is skipped.
    func enqueue(_ field: String, value: String) -> Bool {
        guard outgoing.wait(timeout: .now()) == .success else { return false }
        writer.async { [self] in
            defer { outgoing.signal() }
            guard !lock.withLock({ stopped }) else { return }
            write(field, value: value)
        }
        return true
    }

    private func write(_ field: String, value: String) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var data = try encoder.encode([field: value])
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        } catch { post(.closed) }
    }

    func stop() {
        lock.withLock {
            stopped = true
            microphone = nil
            latestScreenFrame = nil
            pendingImage = nil
            if let child, child.isRunning { child.terminate() }
            child = nil
        }
        writer.async { [input] in try? input.fileHandleForWriting.close() }
    }
}
