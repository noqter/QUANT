// Local fixtures only. No LAN listener, screen access, device playback, or posted events.
import CryptoKit
import Carbon.HIToolbox
import IOKit.hidsystem
import ScreenCaptureKit
import AVFAudio
import CoreImage
import Foundation
import JavaScriptCore
import Security
import Vision

@main
struct BridgeFixtures {
    // Load the actual adapted script without a web view. The isolated JS
    // context has no real DOM, network, timers or access to media devices.
    fileprivate static func mobileContext(_ html: String, mode: String, delayedPair: Bool = false) -> JSContext {
        let page = html.contains("__MODE__") ? BridgeProtocol.mobilePage(html, mode: mode, typing: true)
            .replacingOccurrences(of: "__MODE__", with: mode)
            .replacingOccurrences(of: "__API__", with: "/") : html
        let source = page.components(separatedBy: "<script>")[1].components(separatedBy: "</script>")[0]
        let context = JSContext()!
        context.exceptionHandler = { _, error in fatalError(error?.toString() ?? "JS fixture failed") }
        let keys = html.components(separatedBy: "data-k=\"").dropFirst().compactMap { $0.split(separator: "\"").first }
        let buttons = String(decoding: try! JSONEncoder().encode(keys.map(String.init)), as: UTF8.self)
        context.evaluateScript("""
            const nodes={}, timers=new Map(), revoked=[], sent=[], keys={}, sizes={}, calls=[];
            let token=0, issued=0, requested=0, completeFrame, completePair, nextAudio, audioBytes=[];
            const crypto={getRandomValues:a=>a}, location={pathname:'/'}, addEventListener=()=>{};
            const document={documentElement:{lang:'en'},
              querySelectorAll:s=>s==='[data-k]'?Object.values(keys):s==='[data-size]'?Object.values(sizes):[],
              getElementById:id=>nodes[id]??={src:'',style:{},setPointerCapture(){},
                hasPointerCapture(){return true},removeAttribute(k){delete this[k]}}};
            for(const k of \(buttons))keys[k]={dataset:{k}};
            for(const size of [0,640,960,1280])sizes[size]={dataset:{size},classList:{toggle(){}}};
            const URL={createObjectURL:()=>'blob:'+ ++issued,revokeObjectURL:s=>{if(s)revoked.push(s)}};
            const setInterval=(fn,ms)=>{timers.set(++token,{fn,ms});return token}, setTimeout=setInterval;
            const clearInterval=id=>timers.delete(id), clearTimeout=clearInterval;
            function fire(ms){
              const [id,job]=[...timers].find(([,job])=>job.ms===ms);
              timers.delete(id);job.fn()
            }
            const fetch=async (path,options)=>{
              calls.push([path.split('/').pop(),options.headers['X-Sequence']]);
              if(path.endsWith('/put'))sent.push(options.body);
              if(path.endsWith('/get')&&mode==='speaker'){
                if(options.headers['X-Wait']!=='1')throw Error('Missing audio long poll');
                await new Promise(done=>nextAudio=done)
              }
              return {ok:true,status:200,headers:{get:()=> '1'},
                text:async()=> \(delayedPair ? "new Promise(resolve=>completePair=resolve)" : "'ok'"),
                arrayBuffer:async()=>Uint8Array.from(audioBytes).buffer,
                blob:()=>new Promise(resolve=>{requested++;completeFrame=resolve})}
            };
            """)
        context.evaluateScript(source)
        return context
    }

    private static func checkDisconnect(_ html: String) throws {
        let mirror = mobileContext(html, mode: "second")
        mirror.evaluateScript("completeFrame({})")
        precondition(mirror.evaluateScript("nodes.display.src==='blob:1'").toBool())
        precondition(mirror.evaluateScript("requested===2 && issued===1").toBool())
        mirror.evaluateScript("nodes.end.onclick();completeFrame({})")
        precondition(mirror.evaluateScript("issued===1 && !nodes.display.src && revoked.join()==='blob:1'").toBool())
        let pad = mobileContext(html, mode: "touchpad")
        pad.evaluateScript("nodes.erase.onpointerdown({pointerId:1});fire(430)")
        pad.evaluateScript("nodes.erase.onpointerdown({pointerId:2});fire(430)")
        precondition(pad.evaluateScript("[...timers.values()].some(t=>t.ms===20)").toBool())
        precondition(pad.evaluateScript("[...timers.values()].filter(t=>t.ms===100).length===1").toBool())
        pad.evaluateScript("nodes.end.onclick()")
        precondition(pad.evaluateScript("timers.size===0").toBool())

        let pairing = mobileContext(html, mode: "wificam", delayedPair: true)
        pairing.evaluateScript("nodes.end.onclick();completePair('124578')")
        let codeCleared = pairing.evaluateScript("!nodes.code.textContent && !timers.size").toBool()
        let mic = mobileContext(html, mode: "wifimic")
        mic.evaluateScript("""
            let mediaRequests=0, resume;
            class AudioContext { resume(){return new Promise(done=>resume=done)} async close(){} }
            const navigator={mediaDevices:{getUserMedia:async()=>{mediaRequests++;return {getTracks:()=>[]}}}};
            nodes.run.onclick();nodes.end.onclick();resume()
            """)
        let silent = mic.evaluateScript("mediaRequests===0").toBool()
        print("Late completion after disconnect, pairing cleared = \(codeCleared), mic request suppressed = \(silent)")
        if !codeCleared || !silent { throw QError("A disconnected page continued an in-flight operation.") }

        for completion in ["started()", "failed(new Error('Stopped'))"] {
            let speaker = mobileContext(html, mode: "speaker")
            speaker.evaluateScript("""
                let started,failed;
                class AudioContext {
                  resume(){return new Promise((ok,err)=>{started=ok;failed=err})}
                  async close(){}
                }
                nodes.listen.onclick();nodes.listen.onclick();\(completion)
                """)
            guard speaker.evaluateScript("alive && audio===null && nodes.listen.textContent==='Play'").toBool() else {
                throw QError("A delayed audio start overrode Stop on the phone speaker.")
            }
        }
        let denied = mobileContext(html, mode: "speaker")
        denied.evaluateScript("""
            class AudioContext {async resume(){throw new Error('Unavailable')} async close(){}}
            nodes.listen.onclick()
            """)
        precondition(denied.evaluateScript("alive && audio===null && nodes.status.textContent.includes('retry')").toBool())
    }

    @MainActor static func main() async {
        do { try await runTests() }
        catch {
            print("Bridge fixture failure. \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor private static func runTests() async throws {
        for ip in ["192.168.1.2", "10.1.2.3", "172.16.0.1", "172.31.255.254"] {
            precondition(BridgeLAN.isPrivate(ip))
        }
        for ip in ["", "127.0.0.1", "169.254.1.2", "172.32.0.1", "172.15.0.1", "0.0.0.0", "10.1.2.3/24", "10.0.0.1\0bad"] {
            precondition(!BridgeLAN.isPrivate(ip))
        }
        let ip = "192.168.1.2"
        let identity = try BridgeProtocol.identity(for: ip)
        precondition(identity.key.contains("PRIVATE KEY") && !identity.cert.contains("PRIVATE KEY"))
        let payload = identity.cert.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: payload),
              SecCertificateCreateWithData(nil, der as CFData) != nil else { fatalError("invalid identity") }

        let html = try String(contentsOfFile: "ui/mobile.html", encoding: .utf8)
        try checkDisconnect(html)
        let restricted = BridgeProtocol.mobilePage(html, mode: "touchpad", typing: false)
        precondition(restricted.contains("display:none!important }") && restricted.contains("active Mac window"))
        let mobile = BridgeProtocol.mobilePage(html, mode: "wifimic", typing: false)
        precondition(mobile.contains("class PCM extends") && !mobile.contains("nth-of-type(n+4)"))

        func parse(_ json: String, _ mode: String = "wificam") -> BridgeEvent? {
            BridgeProtocol.event(Data(json.utf8), mode: mode, ip: ip)
        }
        let ticket = #"{"url":"https://192.168.1.2:4255/sample/","obs":"http://127.0.0.1:3910/example","fingerprint":"AB:CD"}"#
        guard case let .ticket(_, _, _, qr)? = parse(ticket), qr != nil else { fatalError("missing QR") }
        precondition(parse(ticket.replacingOccurrences(of: "127.0.0.1", with: ip)) == nil)
        precondition(parse(ticket.replacingOccurrences(of: "3910/example", with: "3910@192.168.1.2/example")) == nil)
        guard case .pair("328745", "192.168.1.3")? = parse(#"{"pair":"328745","ip":"192.168.1.3"}"#) else {
            fatalError("pairing")
        }
        precondition(parse(#"{"pair":"1A2745","ip":"192.168.1.3"}"#) == nil)
        guard case .failure? = parse(#"{"pair":"328745","ip":"203.0.113.1"}"#) else { fatalError("peer") }
        guard case .ready? = parse(#"{"ready":true}"#) else { fatalError("approval") }
        let fallback = #"{"jpegReason":"decoder"}"#
        guard case .jpegReason(.decoder)? = parse(fallback) else { fatalError("missing decoder diagnostic") }
        let playback = #"{"speaker":{"state":"playing","peak":37,"bufferMs":79,"seq":12}}"#
        guard case .speaker(let reading)? = parse(playback, "speaker") else { fatalError("missing browser report") }
        precondition(parse(playback, "touchpad") == nil && parse(playback, "wificam") == nil)
        for pair in [("37", "-1"), ("37", "101"), ("79", "1001"), ("playing", "unexpected"), ("12", "0")] {
            precondition(parse(playback.replacingOccurrences(of: pair.0, with: pair.1), "speaker") == nil)
        }
        var health = BridgeSpeakerHealth()
        let time = ContinuousClock.now
        precondition(health.phone(now: time) == .idle)
        health.receive(reading, now: time)
        precondition(health.phone(now: time + .seconds(1)) == .playing)
        health.receive(reading, now: time + .seconds(3))
        precondition(health.phone(now: time + .seconds(4)) == .stale)
        health.receive(.init(state: .stopped, peak: 0, bufferMs: 0, seq: 14), now: time)
        health.receive(.init(state: .playing, peak: 99, bufferMs: 160, seq: 13), now: time)
        precondition(health.phone(now: time + .seconds(6)) == .stopped)
        precondition(BridgeSpeakerHealth.guidance(.signal, .playing).contains("Test phone sound"))
        precondition(BridgeSpeakerHealth.guidance(.silent, .silent).contains("volume"))
        precondition(BridgeSpeakerHealth.guidance(.waiting, .waiting).contains("Recording"))
        precondition(BridgeSpeakerHealth.guidance(.decodeError, .waiting).contains("format"))
        precondition(parse(fallback, "speaker") == nil && parse(#"{"jpegReason":"arbitrary"}"#) == nil)
        let pcm = #"{"pcm":"AAABAP9/AIA="}"#
        guard case let .pcm(bytes)? = parse(pcm, "wifimic") else { fatalError("pcm") }
        precondition(parse(pcm, "wificam") == nil && parse(#"{"pcm":"AA=="}"#, "wifimic") == nil)
        let mono = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let recording = BridgePCM.microphone(bytes, format: mono)!
        precondition(recording.frameLength == 4 && recording.floatChannelData![0][3] == -1)
        precondition(recording.floatChannelData![0][2] > 0.99)
        for interleaved in [false, true] {
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                       channels: 2, interleaved: interleaved)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3)!
            buffer.frameLength = 3
            for (i, sample) in [Float(0.5), 1.1, .nan].enumerated() {
                buffer.floatChannelData![0][i * buffer.stride] = sample
                buffer.floatChannelData![1][i * buffer.stride] = -sample
            }
            let stereo = try BridgePCM.stereo(buffer)
            precondition([UInt8](stereo) == [0,64,0,192,255,127,0,128,0,0,0,0])
        }

        func image(_ width: Int) -> Data {
            let color = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
            return CIContext().jpegRepresentation(of: color.cropped(to: CGRect(x: 0, y: 0, width: width, height: 160)),
                                                   colorSpace: CGColorSpaceCreateDeviceRGB())!
        }
        let jpeg = image(720)
        precondition(BridgeProtocol.thumbnail(jpeg)?.width == 540)
        precondition(BridgeProtocol.thumbnail(image(1281)) == nil && BridgeProtocol.thumbnail(Data()) == nil)
        precondition(parse(#"{"jpeg":"AA==","fps":25}"#) == nil)
        guard case .image(_, 25)? = parse("{\"jpeg\":\"\(jpeg.base64EncodedString())\",\"fps\":25}") else {
            fatalError("camera decode")
        }

        func action(_ key: String, _ text: String? = nil, typing: Bool = false) -> BridgeAction? {
            BridgeAction(BridgeInput(k: key, x: -900, y: 880, text: text), typing: typing)
        }
        precondition(action("move") == .move(-300, 300))
        precondition(action("left") == .click(false) && action("right") == .click(true))
        precondition(action("erase") == nil && action("text", "Hello") == nil)
        precondition(action("return", typing: true) == nil && action("text", "A\nB", typing: true) == nil)
        precondition(action("text", "Hello", typing: true) == .text("Hello"))
        precondition(action("text", String(repeating: "A", count: 401), typing: true) == nil)
        let pad = BridgeTouch()
        precondition(BridgeTouch.block(secure: true, flags: [.maskCommand]) == .secureInput)
        precondition(BridgeTouch.block(secure: false, flags: [.maskAlternate]) == .modifiers)
        precondition(BridgeTouch.block(secure: false, flags: []) == nil)
        func permitted(_ key: String, _ time: Double, secure: Bool = false, flags: CGEventFlags = []) -> Bool {
            pad.allowed(BridgeInput(k: key, x: 1, y: 1, text: "Hello"), typing: true, now: time,
                        secure: secure, flags: flags) != nil
        }
        precondition(!permitted("text", 1, secure: true) && !permitted("left", 1, flags: .maskCommand))
        precondition(permitted("text", 1) && !permitted("erase", 1.49))
        precondition(permitted("move", 1.49) && !permitted("move", 1.49, flags: .maskControl))
        precondition(permitted("erase", 1.5) && !permitted("erase", 1.55) && permitted("erase", 1.61))
        precondition(permitted("play", 2) && !permitted("more", 2.12) && permitted("more", 2.16))

        // The sender waits for an acknowledgement before writing the rest. A
        // read that delays the first line until EOF would fail this fixture.
        let pipe = Pipe(), ack = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let writer = pipe.fileHandleForWriting
            defer { try? writer.close() }
            try? writer.write(contentsOf: Data("pair\n".utf8))
            guard ack.wait(timeout: .now() + 2) == .success else { return }
            try? writer.write(contentsOf: Data(repeating: 88, count: 90_000))
            try? writer.write(contentsOf: Data("\nready\n".utf8))
        }
        var lengths = [Int]()
        BridgeProtocol.lines(from: pipe.fileHandleForReading) { line in
            lengths.append(line.count)
            ack.signal()
        }
        precondition(lengths == [4, 90_000, 5])
        // Interleave control lines with a binary payload containing newlines
        // and a partial header. The next control must still be readable.
        let mixed = Pipe()
        let packets = Data("ok\n".utf8) + Data([0, 0, 0, 5, 29, 0xff, 0xd8, 10, 0xff, 0xd9]) + Data("clear\n".utf8)
        try mixed.fileHandleForWriting.write(contentsOf: packets.prefix(5))
        try mixed.fileHandleForWriting.write(contentsOf: packets.dropFirst(5))
        try mixed.fileHandleForWriting.close()
        var received = [String]()
        BridgeProtocol.lines(from: mixed.fileHandleForReading, image: { data, fps in
            precondition(data == Data([0xff, 0xd8, 10, 0xff, 0xd9]) && fps == 29)
            received.append("frame")
        }) { line in received.append(String(decoding: line, as: UTF8.self)) }
        precondition(received == ["ok", "frame", "clear"])
        var counter = BridgeFrameRate()
        for i in 0...45 { counter.record(at: 140 + Double(i) / 30) }
        precondition(counter.value(at: 141.5) == 30 && counter.value(at: 143) == nil)
        counter.record(at: 144)
        precondition(counter.value(at: 144) == nil)
        for i in 1...5 { counter.record(at: 144 + Double(i) / 4) }
        precondition(counter.value(at: 145.25) == 4)
        var sample = BridgeMotionSample(start: 10)
        for i in 1...300 { sample.record(at: 10 + Double(i) / 30) }
        precondition(sample.rate == 30 && sample.longestPause == 33)
        var stalled = BridgeMotionSample(start: 10)
        for i in 1...38 { stalled.record(at: 10 + Double(i) / 4) }
        stalled.record(at: 22)
        precondition(stalled.rate == 3.8 && stalled.longestPause == 500)
        try await BridgeLoopback.run()
        print("Bridge fixtures passed")
    }
}

// Keep both sides of the test on loopback. Only the ephemeral certificate
// fingerprint supplied through the child pipe is trusted for this session.
private final class LocalTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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

@MainActor
private final class LocalPhone {
    private(set) var page = ""
    let base: URL
    let obs: URL?
    let origin: String
    let session: URLSession

    init(address: String, obs: String, fingerprint: String) throws {
        guard let base = URL(string: address), base.host == BridgeLAN.loopback, base.scheme == "https",
              let port = base.port, !fingerprint.isEmpty else { throw QError("Missing loopback ticket.") }
        self.base = base
        self.origin = "https://127.0.0.1:\(port)"
        self.obs = obs.isEmpty ? nil : URL(string: obs)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config, delegate: LocalTLS(fingerprint), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    @discardableResult
    func request(_ action: String, data: Data? = nil, status: Int = 200, headers: [String: String] = [:],
                 browser: Bool = false) async throws -> (Data, HTTPURLResponse) {
        guard let url = browser ? obs : base, url.host == BridgeLAN.loopback else {
            throw QError("Missing local browser address.")
        }
        var request = URLRequest(url: action.isEmpty ? url : url.appendingPathComponent(action))
        if !action.isEmpty && !browser {
            request.httpMethod = "POST"
            request.httpBody = data
            request.setValue(origin, forHTTPHeaderField: "Origin")
            request.setValue(String(repeating: "a", count: 32), forHTTPHeaderField: "X-QUANT")
        }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (body, response) = try await session.data(for: request)
        guard let reply = response as? HTTPURLResponse, status == 0 || reply.statusCode == status else {
            throw QError("Unexpected status for \(action), expected \(status), received \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return (body, reply)
    }

    func pairing(_ mode: String) async throws -> String {
        page = String(decoding: try await request("").0, as: UTF8.self)
        guard page.contains("mode='\(mode)'"), page.contains("api='\(base.path())'"), page.contains("lang=\"en\""),
              !page.contains("PRIVATE KEY") else { throw QError("Unexpected phone page.") }
        try await request("get", status: 403)
        try await request("pair", status: 403, headers: ["Origin": "https://127.0.0.1:1"])
        let code = String(decoding: try await request("pair").0, as: UTF8.self)
        precondition(code.utf8.count == 6 && code.allSatisfy(\.isNumber))
        try await request("put", data: Data([1, 2]), status: 403)
        try await request("speaker", data: Data("{}".utf8), status: 403)
        try await request("pair", status: 409, headers: ["X-QUANT": String(repeating: "b", count: 32)])
        return code
    }

    func nextData(revision: String? = nil) async throws -> (Data, String?) {
        for _ in 0..<100 {
            let (bytes, reply) = try await request("get", status: 0, headers: ["X-Revision": revision ?? ""])
            if reply.statusCode == 200 { return (bytes, reply.value(forHTTPHeaderField: "X-Revision")) }
            guard reply.statusCode == 204 else { throw QError("Unexpected data status.") }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw QError("Timed out waiting for phone data.")
    }

    func assertClosed() async throws {
        for _ in 0..<20 {
            do {
                try await request("", status: 0)
                try await Task.sleep(for: .milliseconds(20))
            } catch is URLError { return }
        }
        throw QError("The bridge was still listening after disconnection.")
    }
}

@MainActor
private enum BridgeLoopback {
    static func selection(_ mode: String, typing: Bool = true) -> BridgeSelection {
        let panel = BridgePanel(id: mode)
        let result = panel.selection(ip: BridgeLAN.loopback, display: 17, route: 29, typing: typing)
        precondition(result.mode == mode && result.canStart)
        precondition(result.display == (mode == "second" ? 17 : 0))
        precondition(result.route == (mode == "wifimic" ? 29 : 0))
        precondition(result.typing == (mode == "touchpad" && typing))
        precondition(!panel.selection(ip: "", display: 17, route: 29, typing: false).canStart)
        if mode == "second" {
            precondition(!panel.selection(ip: BridgeLAN.loopback, display: 0, route: 0, typing: false).canStart)
        }
        return result
    }

    static func wait(_ title: String, until test: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !test() {
            if ProcessInfo.processInfo.systemUptime > deadline { throw QError("Timed out waiting for \(title).") }
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    static func bars(width: Int = 960, height: Int = 540) -> CIImage {
        let field = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        return CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: width / 2, height: height))
            .composited(over: field)
    }

    static func checkBars(_ image: CGImage) {
        var pixels = [UInt8](repeating: 0, count: 64)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress!, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        precondition(pixels[33] > 230 && pixels[38] < 25)
    }

    static func camera() async throws {
        let controller = BridgeSession()
        defer { controller.stop() }
        controller.start(selection("wificam"))
        try await wait("camera QR") { controller.phase != .preparing }
        guard controller.phase == .scanning, controller.qr != nil else { throw QError(controller.message) }
        let phone = try LocalPhone(address: controller.address, obs: controller.obs, fingerprint: controller.fingerprint)
        controller.approve()
        precondition(controller.phase == .scanning)
        let code = try await phone.pairing("wificam")
        try await wait("camera pairing") { controller.phase == .confirming }
        precondition(controller.code == code && controller.qr == nil && controller.address.isEmpty)
        try await phone.request("frame", status: 204, browser: true)
        controller.approve()
        try await wait("camera approval") { controller.phase == .connected }
        precondition(controller.code.isEmpty && !controller.obs.isEmpty)
        // Simulate camera callbacks, including a JPEG completed after Stop.
        // The script chooses the facing mode, scales and throttles the frames.
        let js = BridgeFixtures.mobileContext(phone.page, mode: "wificam")
        js.evaluateScript("""
            let stopped=0,options,nextFrame,encode,draws=0;
            const navigator={mediaDevices:{getUserMedia:async opts=>{
              options=opts;return {getTracks:()=>[{stop(){stopped++}}]}
            }}};
            const performance={now:()=>0};
            const canvas={getContext:()=>({drawImage(){draws++}}),toBlob:callback=>encode=callback};
            document.createElement=()=>canvas;
            Object.assign(nodes.camera,{videoWidth:1920,videoHeight:1080,play:async()=>{},
              requestVideoFrameCallback:callback=>nextFrame=callback});
            nodes.flip.onclick();sizes[640].onclick();nodes.run.onclick()
            """)
        precondition(js.evaluateScript("options.video.facingMode==='user' && canvas.width===640 && canvas.height===360").toBool())
        js.evaluateScript("encode({size:4500});nextFrame(15);nextFrame(34);nodes.run.onclick();encode({size:4600});nextFrame(80)")
        precondition(js.evaluateScript("draws===2 && stopped===1 && sent.length===1 && calls.slice(-2).join()==='put,1,clear,2'").toBool())
        js.evaluateScript("nodes.end.onclick()")
        let browser = try await phone.request("", browser: true)
        precondition(String(decoding: browser.0, as: UTF8.self).contains("/stream"))
        let jpeg = CIContext().jpegRepresentation(of: bars(), colorSpace: CGColorSpaceCreateDeviceRGB())!
        try await phone.request("put", data: Data([1,2,3,4]), status: 400)
        try await phone.request("put", data: jpeg, headers: ["X-Sequence": "2", "X-Camera-Fallback": "profile"])
        try await wait("camera preview") { controller.preview != nil }
        precondition(controller.preview?.width == 540 && controller.camera.jpegReason == .profile)
        checkBars(controller.preview!)
        let frame = try await phone.request("frame", browser: true)
        precondition(frame.0 == jpeg && frame.1.mimeType == "image/jpeg")
        try await phone.request("clear", headers: ["X-Sequence": "3"])
        try await wait("preview clearing") { controller.preview == nil }
        precondition(controller.camera.jpegReason == nil)
        try await phone.request("put", data: jpeg, headers: ["X-Sequence": "2"])
        try await phone.request("frame", status: 204, browser: true)
        try await phone.request("bye")
        try await wait("camera disconnection") { controller.phase == .idle }
        precondition(controller.peer.isEmpty && controller.obs.isEmpty && controller.preview == nil && controller.selection == nil)
        try await phone.assertClosed()
        print("wificam: HTTPS pairing and consent, thumbnail contrast, exact OBS JPEG, late-frame suppression and disconnect passed")
    }

    static func pairWithoutAccess(_ controller: BridgeSession, typing: Bool = false) async throws -> LocalPhone {
        controller.start(selection("touchpad", typing: typing))
        try await wait("touchpad QR") { controller.phase != .preparing }
        guard controller.phase == .scanning, controller.qr != nil else { throw QError(controller.message) }
        let phone = try LocalPhone(address: controller.address, obs: controller.obs, fingerprint: controller.fingerprint)
        precondition(!controller.checkPointerAccess() && !controller.pointerReady)
        precondition(controller.phase == .scanning && controller.qr != nil)
        let code = try await phone.pairing("touchpad")
        try await wait("touchpad confirmation") { controller.phase == .confirming }
        precondition(controller.code == code && controller.peer == BridgeLAN.loopback)
        precondition(!phone.page.contains("nth-of-type(n+4)") == typing)
        return phone
    }

    static func touchpadPermissions() async throws {
        // AX information is diagnostic only. None of these states may
        // change the authoritative pointer gate exercised below.
        precondition(QPointerHint(anyAX: false, allAX: nil) == .unavailable)
        precondition(QPointerHint(anyAX: false, allAX: false) == .unavailable)
        precondition(QPointerHint(anyAX: true, allAX: false) == .someApps)
        precondition(QPointerHint(anyAX: true, allAX: true) == .trusted)
        precondition(QPointerHint(anyAX: true, allAX: nil) == .trusted)
        var permission = false
        let move = Data(#"{"k":"move","x":2,"y":-1}"#.utf8)
        var delivered = 0
        let controller = BridgeSession(pointerAccess: { permission }, pointerInput: { input, typing in
            precondition(permission && !typing && BridgeAction(input, typing: typing) == .move(2, -1))
            delivered += 1
        })
        defer { controller.stop() }

        func checkStopped(_ phone: LocalPhone) async throws {
            precondition(controller.phase == .idle && !controller.pointerReady && controller.selection == nil)
            precondition(controller.code.isEmpty && controller.peer.isEmpty && controller.lastGesture == nil)
            try await phone.assertClosed()
        }

        // Denied access must leave the same request pending on both sides.
        // Verify a real ticket is decodable, not merely a non-nil image.
        controller.start(selection("touchpad", typing: false))
        try await wait("touchpad QR decoding") { controller.phase != .preparing }
        guard let qr = controller.qr, controller.phase == .scanning, !controller.pointerReady else {
            throw QError("No readable QR ticket before permission.")
        }
        let scan = VNDetectBarcodesRequest()
        scan.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: qr).perform([scan])
        precondition(scan.results?.count == 1 && scan.results?.first?.payloadStringValue == controller.address)
        controller.stop()
        let phone = try await pairWithoutAccess(controller)
        let code = controller.code
        precondition(!controller.checkPointerAccess() && controller.phase == .confirming)
        permission = true
        precondition(controller.checkPointerAccess() && controller.pointerReady)
        try await phone.request("put", data: move, status: 403)
        permission = false // A stale positive UI state must not authorize the phone.
        controller.approve()
        precondition(!controller.pointerReady && controller.phase == .confirming && controller.code == code)
        let pending = try await phone.request("pair").0
        precondition(pending == Data(code.utf8))
        try await phone.request("put", data: move, status: 403)
        precondition(delivered == 0)
        permission = true
        controller.approve()
        try await wait("touchpad approval after permission grant") { controller.phase == .connected }
        let approved = try await phone.request("pair").0
        precondition(approved == Data("ok".utf8) && controller.pointerReady && controller.code.isEmpty)
        permission = false
        precondition(!controller.checkPointerAccess())
        try await checkStopped(phone)

        // Revoke between approval and acknowledgement, once with an explicit
        // permission poll and once relying on the ready event itself.
        for poll in [true, false] {
            let pending = try await pairWithoutAccess(controller)
            permission = true
            controller.approve()
            precondition(controller.phase == .authorizing)
            permission = false
            if poll {
                precondition(!controller.checkPointerAccess())
            } else {
                try await wait("revocation on touchpad ready") { controller.phase == .idle }
            }
            try await checkStopped(pending)
        }

        let fresh = try await pairWithoutAccess(controller)
        precondition(fresh.base != phone.base)
        permission = true
        controller.approve()
        try await wait("touchpad reconnection") { controller.phase == .connected }
        try await phone.assertClosed()
        try await fresh.request("put", data: move)
        try await wait("synthetic pointer input") { delivered == 1 }
        permission = false
        // The listener may close before the HTTP acknowledgement arrives.
        do { try await fresh.request("put", data: move) }
        catch let error as URLError where error.code == .networkConnectionLost { }
        try await wait("revocation on touchpad input") { controller.phase == .idle }
        try await checkStopped(fresh)
        precondition(delivered == 1)
        print("Touchpad QR before permission, pending code, retry, revocation during approval, connection and input, and listener shutdown passed")
    }

    static func recordingPermissions() async throws {
        for mode in ["speaker", "second"] {
            var allowed = false
            let controller = BridgeSession(recordingAccess: { allowed })
            defer { controller.stop() }
            controller.start(selection(mode))
            try await wait("recording QR") { controller.phase != .preparing }
            guard controller.phase == .scanning else { throw QError(controller.message) }
            let phone = try LocalPhone(address: controller.address, obs: controller.obs, fingerprint: controller.fingerprint)
            let code = try await phone.pairing(mode)
            try await wait("pending capture") { controller.phase == .confirming }
            controller.approve()
            precondition(!controller.recordingReady && controller.phase == .confirming && controller.code == code)
            let pending = try await phone.request("pair").0
            precondition(pending == Data(code.utf8))
            allowed = true
            precondition(controller.checkRecordingAccess() && controller.phase == .confirming)
            // A fresh user decision is still required. Revoke before the
            // server replies so no system capture can start in a fixture.
            controller.approve()
            precondition(controller.phase == .authorizing)
            allowed = false
            try await wait("permission lost before recording") { controller.phase == .idle }
            precondition(!controller.sharing && !controller.recordingReady)
            try await phone.assertClosed()
        }
        print("Speaker and mirror keep the pending phone locked through permission changes")
    }

    static func declineAndReconnect() async throws {
        var controller: BridgeSession? = BridgeSession(pointerAccess: { false }, pointerInput: { _, _ in
            fatalError("Input before touchpad approval.")
        })
        defer { controller?.stop() }
        let first = try await pairWithoutAccess(controller!, typing: true)
        controller?.stop()
        precondition(controller?.selection == nil && controller?.code == "" && controller?.phase == .idle)
        let second = try await pairWithoutAccess(controller!)
        try await first.assertClosed()
        precondition(first.base != second.base)
        let released = { [weak controller] in controller == nil }
        controller = nil
        precondition(released())
        try await second.assertClosed()
        print("Touchpad decline, reconnect without typing, fresh ticket and deinit shutdown passed")
    }

    /// Observe the transport directly for modes whose approved UI session would
    /// operate a real device, and for inspecting raw touchpad messages.
    final class Observer {
        var events = [BridgeEvent]()
        lazy var link = BridgeLink { [weak self] event in self?.events.append(event) }

        @MainActor func next() async throws -> BridgeEvent {
            try await BridgeLoopback.wait("bridge event") { !self.events.isEmpty }
            let event = events.removeFirst()
            if case .failure(let message) = event { throw QError(message) }
            return event
        }

        @MainActor func open(_ mode: String) async throws -> LocalPhone {
            let options = BridgeLoopback.selection(mode)
            link.start(mode: options.mode, ip: options.ip, typing: options.typing)
            guard case .ticket(let url, let obs, let fingerprint, let qr) = try await next(),
                  qr != nil, obs.isEmpty else { throw QError("Missing or unexpected \(mode) ticket.") }
            let phone = try LocalPhone(address: url, obs: obs, fingerprint: fingerprint)
            let code = try await phone.pairing(mode)
            guard case .pair(let received, let ip) = try await next(), ip == BridgeLAN.loopback, received == code else {
                throw QError("Mismatched pairing request.")
            }
            link.send("allow", value: "000000")
            let denied = try await phone.request("pair").0
            precondition(denied == Data(code.utf8))
            link.send("allow", value: code)
            guard case .ready = try await next() else { throw QError("Missing approval.") }
            let approved = try await phone.request("pair").0
            precondition(approved == Data("ok".utf8))
            return phone
        }
    }

    static func mic(_ phone: LocalPhone, _ observer: Observer) async throws {
        // Exercise the page's real fallback processor and resampling logic.
        let js = BridgeFixtures.mobileContext(phone.page, mode: "wifimic")
        js.evaluateScript("""
            let closed=0,stopped=0,settings;
            class Blob {constructor(parts){this.parts=parts}}
            class AudioContext {
              constructor(){this.sampleRate=44100}
              async resume(){} async close(){closed++}
              createMediaStreamSource(){return {connect(){}}}
              createScriptProcessor(){return {connect(){},disconnect(){}}}
            }
            const navigator={mediaDevices:{getUserMedia:async opts=>{
              settings=opts;return {getTracks:()=>[{stop(){stopped++}}]}
            }}};
            nodes.run.onclick()
            """)
        precondition(js.evaluateScript("settings.audio.channelCount===1 && !settings.video && live").toBool())
        js.evaluateScript("""
            const inputData=Float32Array.from({length:882},(_,i)=>i<220?1.5:i<441?-1.5:i<661?.25:-.5);
            processor.onaudioprocess({inputBuffer:{getChannelData:()=>inputData}})
            """)
        let bytes = js.evaluateScript("Array.from(new Uint8Array(sent[0].parts[0]))").toArray() as! [NSNumber]
        let payload = Data(bytes.map(\.uint8Value))
        precondition(payload.count == 1920)
        js.evaluateScript("nodes.run.onclick();nodes.end.onclick()")
        precondition(js.evaluateScript("closed===1 && stopped===1 && !live && !timers.size").toBool())
        try await phone.request("put", data: Data([1, 2, 3]), status: 400)
        try await phone.request("put", data: payload)
        guard case .pcm(let pcm) = try await observer.next(), pcm == payload,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let output = BridgePCM.microphone(pcm, format: format), let values = output.floatChannelData?[0] else {
            throw QError("Phone microphone packet did not round-trip.")
        }
        precondition(Double(output.frameLength) / output.format.sampleRate == 0.02)
        for i in 0..<960 {
            let frame = Int(Double(i) * (44_100.0 / 48_000))
            let wanted = frame < 220 ? 32767 : frame < 441 ? -32767 : frame < 661 ? 8191 : -16383
            precondition(values[i] == Float(wanted) / 32768)
        }
        let played = DispatchSemaphore(value: 0)
        observer.link.routeMicrophone { bytes in
            precondition(!Thread.isMainThread && bytes == payload)
            played.signal()
        }
        for _ in 0..<12 {
            try await phone.request("put", data: payload)
            precondition(played.wait(timeout: .now() + 2) == .success)
        }
        precondition(observer.events.isEmpty && observer.link.receivedAt != .distantPast)
        print("wifimic: 12 PCM blocks delivered off-main. 882 synthetic samples at 44.1 kHz to 960 mono samples at 48 kHz, clipping, HTTPS, bad packet and track cleanup passed")
    }

    static func touchpad(_ phone: LocalPhone, _ observer: Observer) async throws {
        try await phone.request("speaker", data: Data("{}".utf8), status: 404)
        // Run each tick in its own JS turn so the previous POST can finish.
        // Fractional deltas must survive rounding without sending zero moves.
        let fine = BridgeFixtures.mobileContext(phone.page, mode: "touchpad")
        fine.evaluateScript("""
            const point=(x,y,n=1)=>({pointerId:n,clientX:x,clientY:y});
            const tick=[...timers.values()].find(t=>t.ms===20).fn;
            pad.onpointerdown(point(30,40));pad.onpointermove(point(35,41));tick();
            pad.onpointermove(point(29,39));tick();pad.onpointerup(point(31,40));
            pad.onpointerdown(point(30,40));start-=600;pad.onpointerup(point(35,41));tick()
            """)
        precondition(fine.evaluateScript("sent.map(s=>JSON.parse(s).k).join()==='left,right'").toBool())
        fine.evaluateScript("""
            sent.length=0;
            pad.onpointerdown(point(3,500));
            pad.onpointerdown(point(260,30,2));pad.onpointermove(point(390,40,2));pad.onpointerup(point(390,40,2))
            """)
        for i in 1...250 {
            fine.evaluateScript("pad.onpointermove(point(3+\(i)*0.2,500-\(i)*0.15));tick()")
        }
        fine.evaluateScript("pad.onpointerup(point(53,462.5));tick()")
        precondition(fine.evaluateScript("""
            const moves=sent.map(s=>JSON.parse(s));
            moves[0].k==='move'&&moves[0].x===8&&moves[0].y===-6&&
            moves.slice(1).every(m=>m.k==='move'&&(m.x||m.y)&&Math.abs(m.x)<=1&&Math.abs(m.y)<=1)&&
            moves.reduce((n,m)=>n+m.x,0)===100&&moves.reduce((n,m)=>n+m.y,0)===-75
            """).toBool())
        // Hold one POST open. A click must stay behind the second move,
        // including a final position delivered only in the pointer-up event.
        fine.evaluateScript("""
            sent.length=0;
            let resume;
            const realRequest=request;
            request=(...args)=>{request=realRequest;return new Promise(done=>resume=()=>done(realRequest(...args)))};
            pad.onpointerdown(point(0,0));pad.onpointermove(point(60,40));tick()
            """)
        fine.evaluateScript("pad.onpointerup(point(90,80));keys.left.onclick();resume()")
        precondition(fine.evaluateScript("""
            const ordered=sent.map(s=>JSON.parse(s));
            ordered.length===3&&ordered[0].x===120&&ordered[1].x===60&&ordered[2].k==='left'
            """).toBool())
        fine.evaluateScript("""
            pad.onpointerdown(point(0,0));pad.onpointermove(point(9,8));
            pad.onpointercancel(point(9,8));pad.onpointerup(point(9,8));tick();nodes.end.onclick()
            """)
        precondition(fine.evaluateScript("sent.length===3").toBool())

        let fallback = BridgeFixtures.mobileContext(phone.page, mode: "touchpad")
        fallback.evaluateScript("""
            const finger=(x,y)=>({pointerId:1,clientX:x,clientY:y});
            pad.setPointerCapture=()=>{throw Error('capture not available')};
            pad.hasPointerCapture=()=>false;
            pad.onpointerdown(finger(3,3));pad.onpointerup(finger(33,8));
            pad.onpointerdown(finger(5,5));pad.onpointerleave(finger(-1,5));pad.onpointerup(finger(5,5));
            pad.onpointerdown(finger(1,1));start-=600;pad.onpointerup(finger(1,1));
            """)
        precondition(fallback.evaluateScript("""
            const gestures=sent.map(s=>JSON.parse(s));
            gestures.length===2 && gestures[0].x===60 && gestures[0].y===10 && gestures[1].k==='right'
            """).toBool())
        fallback.evaluateScript("nodes.end.onclick()")

        let js = BridgeFixtures.mobileContext(phone.page, mode: "touchpad")
        js.evaluateScript("""
            pad.onpointerdown({pointerId:1,clientX:3,clientY:500});
            pad.onpointermove({pointerId:1,clientX:500,clientY:10});
            fire(20);pad.onpointerup({pointerId:1,clientX:500,clientY:10});
            keys.left.onclick();keys.right.onclick();keys.up.onclick();keys.play.onclick();keys.erase.onclick();
            nodes.type.value='Grüße 👋';nodes.typeSend.onclick();
            """)
        let messages = js.evaluateScript("sent").toArray() as! [String]
        let expected: [BridgeAction] = [.move(249,-245), .move(248,-245), .move(249,-245), .move(248,-245),
                                        .click(false), .click(true), .wheel(2),
                                        .media(Int(NX_KEYTYPE_PLAY)), .key(CGKeyCode(kVK_Delete)), .text("Grüße 👋")]
        precondition(messages.count == expected.count && js.evaluateScript("nodes.type.value===''").toBool())
        try await phone.request("put", data: Data("invalid".utf8), status: 400)
        var cursor = CGPoint(x: 10, y: 1_000)
        var posted = [CGEvent]()
        for (index, target) in expected.enumerated() {
            try await phone.request("put", data: Data(messages[index].utf8))
            guard case .input(let input) = try await observer.next(),
                  let action = BridgeAction(input, typing: true) else { throw QError("Expected pointer or key event.") }
            precondition(action == target)
            precondition(BridgeAction(input, typing: false) == (index < expected.count - 2 ? target : nil))
            BridgeTouch.emit(action, now: Double(index), cursor: { cursor }) { event in
                if event.type == .mouseMoved { cursor = event.location }
                posted.append(event)
            }
        }
        precondition(cursor == CGPoint(x: 1004, y: 20) && posted.count == 15)
        precondition(posted.prefix(4).reduce(0) { $0 + $1.getIntegerValueField(.mouseEventDeltaX) } == 994)
        precondition(posted.prefix(4).reduce(0) { $0 + $1.getIntegerValueField(.mouseEventDeltaY) } == -980)
        precondition(posted[4...7].map(\.type) == [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp])
        precondition(posted[4...7].allSatisfy { $0.location == cursor && $0.getIntegerValueField(.mouseEventClickState) == 1 })
        precondition(posted[8].type == .scrollWheel && posted[8].getIntegerValueField(.scrollWheelEventDeltaAxis1) == 2)
        precondition(posted.suffix(4).map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp])
        print("Touchpad: HTTPS to 15 native events in a local test sink, no input posted")
        js.evaluateScript(#"nodes.type.value='one\ntwo';nodes.typeSend.onclick()"#)
        guard js.evaluateScript(#"nodes.type.value==='one\ntwo'"#).toBool(),
              js.evaluateScript("sent.length").toInt32() == messages.count else {
            throw QError("The phone discards text that the Mac cannot type.")
        }
        js.evaluateScript("nodes.end.onclick()")
        precondition(js.evaluateScript("timers.size===0").toBool())
        print("touchpad: tap and hold jitter, 250 fractional moves, delayed POST order, second pointer, cancel, full swipe over HTTPS, media and typing checks passed")
    }

    static func screenSample(_ status: SCFrameStatus) throws -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel) == kCVReturnSuccess,
              let pixel else { throw QError("Could not allocate a synthetic frame.") }
        CIContext().render(bars(width: 640, height: 360), to: pixel)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 10), presentationTimeStamp: .zero,
                                        decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(imageBuffer: pixel, formatDescription: CMFormatDescription(imageBuffer: pixel),
                                        sampleTiming: timing)
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
                 as? [NSMutableDictionary], let info = attachments.first else { throw QError("Missing frame metadata.") }
        info[SCStreamFrameInfo.status.rawValue] = status.rawValue
        return sample
    }

    static func display(_ phone: LocalPhone, _ observer: Observer) async throws {
        let capture = BridgeCapture(sound: false, link: observer.link) { fatalError($0) }
        let config = capture.configuration(width: 3840, height: 2160)
        precondition(config.width == 1280 && config.height == 720 && config.minimumFrameInterval == CMTime(value: 1, timescale: 30))
        precondition(!config.capturesAudio && !config.captureMicrophone && config.showsCursor)
        let portrait = capture.configuration(width: 2160, height: 3840)
        precondition(portrait.width == 720 && portrait.height == 1280)
        for (width, height) in [(3840, 2400), (2160, 3840), (2880, 2880), (1400, 3200)] {
            let other = capture.configuration(width: width, height: height)
            precondition(max(other.width, other.height) <= 1280)
            precondition(((other.width + 15) / 16) * ((other.height + 15) / 16) <= 3600)
            precondition(abs(Double(other.width) / Double(other.height) - Double(width) / Double(height)) < 0.01)
        }
        try await phone.request("put", status: 404)
        try capture.consume(screenSample(.idle), of: .screen)
        try await phone.request("get", status: 204)
        try capture.consume(screenSample(.complete), of: .screen)
        let (bytes, revision) = try await phone.nextData()
        guard let revision, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == 640, image.height == 360 else {
            throw QError("Invalid mirrored JPEG.")
        }
        checkBars(image)
        try await phone.request("get", status: 204, headers: ["X-Revision":revision])
        try capture.consume(screenSample(.complete), of: .screen)
        let (_, updated) = try await phone.nextData(revision: revision)
        precondition(updated != nil && updated != revision)
        // A phone can opt into AVC, return from a hidden tab or fall back
        // to JPEG without waiting for a change on the shared desktop.
        try await phone.request("get", status: 415, headers: ["X-Video": "bad"])
        let decoder = BridgeVideoDecoder()
        var lastGeneration: UInt32 = 0
        for _ in 0..<2 {
            try await phone.request("get", status: 204, headers: ["X-Video": "key"])
            guard case .mirror(let generation) = try await observer.next(), generation > lastGeneration else {
                throw QError("Missing new mirror generation.")
            }
            lastGeneration = generation
            capture.setMirrorVideo(generation)
            var key = Data()
            for _ in 0..<20 {
                let (packet, response) = try await phone.request("get", status: 0, headers: ["X-Video": "1", "X-Wait": "1"])
                if response.statusCode == 204 { continue }
                guard response.statusCode == 200, response.mimeType == "application/octet-stream",
                      packet.first == 1, packet.count > 5 else { throw QError("Missing mirror keyframe.") }
                let length = packet.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self)) }
                precondition(length == packet.count - 5)
                key = Data(packet.dropFirst(5))
                break
            }
            let pixelBuffer = try decoder.decode(key, keyFrame: true)
            let source = CIImage(cvPixelBuffer: pixelBuffer)
            checkBars(CIContext().createCGImage(source, from: source.extent)!)
        }
        try await phone.request("get", status: 204)
        guard case .mirror(0) = try await observer.next() else { throw QError("Missing JPEG fallback.") }
        capture.setMirrorVideo(0)
        let (fallback, _) = try await phone.nextData()
        precondition(fallback.starts(with: [0xff, 0xd8]))
        do {
            try capture.consume(screenSample(.suspended), of: .screen)
            throw QError("Expected the mirror to stop on suspension.")
        } catch let error as QError where error.message.contains("interrupted") { }
        print("second: 4K landscape and portrait scaling, 30 fps cap, 640 × 360 JPEG contrast, AVC key refresh, static fallback, HTTPS revisions and suspension passed")
    }

    static func sampleValue(_ index: Int, _ channel: Int) -> Int16 {
        Int16(channel == 0 ? (index * 17) % 30500 - 12500 : 900 - (index * 3) % 12000)
    }

    static func soundSample(offset: Int, count: Int, rate: Int = 48_000) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<2 {
            for frame in 0..<count {
                buffer.floatChannelData![channel][frame] = Float(sampleValue(offset+frame, channel)) / 32768
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                        presentationTimeStamp: CMTime(value: Int64(offset), timescale: CMTimeScale(rate)),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: format.formatDescription, sampleCount: count,
                                          sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                          sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        guard status == noErr, let sample,
              CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                              flags: 0, bufferList: buffer.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sample) == noErr else { throw QError("Could not create synthetic system audio.") }
        return sample
    }

    static func speaker(_ phone: LocalPhone, _ observer: Observer) async throws {
        let capture = BridgeCapture(sound: true, link: observer.link) { fatalError($0) }
        let config = capture.configuration(width: 3840, height: 2160)
        precondition(config.channelCount == 2 && config.sampleRate == 48_000 && config.capturesAudio)
        precondition(!config.showsCursor && !config.captureMicrophone && config.excludesCurrentProcessAudio)
        try await phone.request("put", status: 404)
        try capture.consume(soundSample(offset: 0, count: 570), of: .audio)
        try await phone.request("get", status: 204)
        try capture.consume(soundSample(offset: 570, count: 1450), of: .audio)
        let (first, _) = try await phone.nextData()
        try capture.consume(soundSample(offset: 2020, count: 1820), of: .audio)
        let (second, _) = try await phone.nextData()
        precondition(first.count == 7680 && second.count == 7680)
        try await phone.request("get", status: 204)
        precondition(capture.speakerStatus == .signal)
        try capture.consume(soundSample(offset: 0, count: 2048, rate: 44_100), of: .audio)
        let (converted, _) = try await phone.nextData()
        precondition(converted.count == 7680 && capture.speakerStatus == .signal)
        precondition(!phone.page.contains("__SPEAKER_STATUS__"))
        let status = #"{"state":"playing","peak":31,"bufferMs":120,"seq":12}"#
        for bad in ["invalid", "{}", status.replacingOccurrences(of: "playing", with: "x"),
                    status.replacingOccurrences(of: "31", with: "103"), status.replacingOccurrences(of: "120", with: "-1")] {
            try await phone.request("speaker", data: Data(bad.utf8), status: 400)
        }
        try await phone.request("speaker", data: Data(status.utf8), status: 204)
        guard case .speaker(let report) = try await observer.next(), report.state == .playing, report.peak == 31,
              report.seq == 12, report.bufferMs == 120 else { throw QError("Missing speaker report.") }
        try await phone.request("speaker", data: Data(status.utf8), status: 204)
        let stop = #"{"state":"stopped","peak":0,"bufferMs":0,"seq":13}"#
        try await phone.request("speaker", data: Data(stop.utf8), status: 204)
        guard case .speaker(let final) = try await observer.next(), final.state == .stopped else {
            throw QError("Stale speaker report repeated.")
        }
        let tone = BridgePCM.testTone
        precondition(tone.count == 18 && tone.allSatisfy { $0.count == 3840 })
        let values = tone[2].withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        precondition(stride(from: 0, to: values.count, by: 2).allSatisfy { i in
            values[i] == values[i+1] && values[i].magnitude <= 4096
        })
        precondition(values.max() == 4096 && tone.first?.prefix(4) == Data(count: 4) && tone.last?.suffix(4) == Data(count: 4))

        // Decode the transferred PCM using the page's actual Play handler.
        let js = BridgeFixtures.mobileContext(phone.page, mode: "speaker")
        js.evaluateScript("""
            const played=[];
            class AudioContext {
              constructor(){this.currentTime=1.5}
              async resume(){} async close(){}
              createBuffer(channels,frames,rate){
                const values=Array.from({length:channels},()=>new Float32Array(frames));
                return {duration:frames/rate,values,getChannelData:i=>values[i]}
              }
              createBufferSource(){return {connect(){},start(t){played.push({t,buffer:this.buffer})}}}
            }
            """)
        js.evaluateScript("nodes.listen.onclick()")
        for (index, block) in [first, second].enumerated() {
            js.setObject([UInt8](block), forKeyedSubscript: "packet" as NSString)
            js.evaluateScript("audioBytes=packet;nextAudio()")
            let start = js.evaluateScript("played[\(index)].t").toDouble()
            precondition(abs(start - (1.57 + Double(index) * 0.04)) < 0.000001)
            for channel in 0..<2 {
                let samples = js.evaluateScript("Array.from(played[\(index)].buffer.values[\(channel)])").toArray() as! [NSNumber]
                precondition(samples.count == 1920)
                for frame in samples.indices {
                    precondition(samples[frame].floatValue == Float(sampleValue(index*1920+frame, channel)) / 32768)
                }
            }
        }
        js.evaluateScript("nodes.listen.onclick();nextAudio();nodes.end.onclick()")
        precondition(js.evaluateScript("audio===null && !alive").toBool())
        print("speaker: 3 irregular CMSampleBuffers to 2 × 40 ms HTTPS packets, all 7680 values, playback times and delayed Stop verified")
    }

    static func run() async throws {
        guard Q.executable("node") != nil else {
            print("Node.js is optional in minimal builds. Loopback checks skipped.")
            return
        }
        try await camera()
        try await touchpadPermissions()
        try await recordingPermissions()
        try await declineAndReconnect()
        for mode in ["wifimic", "touchpad", "second", "speaker"] {
            let observer = Observer()
            defer { observer.link.stop() }
            let phone = try await observer.open(mode)
            switch mode {
            case "wifimic": try await mic(phone, observer)
            case "touchpad": try await touchpad(phone, observer)
            case "second": try await display(phone, observer)
            case "speaker": try await speaker(phone, observer)
            default: throw QError("No checks for this mode.")
            }
            try await phone.request("bye")
            guard case .closed = try await observer.next() else { throw QError("Expected a closed connection.") }
            try await phone.assertClosed()
        }
    }
}
