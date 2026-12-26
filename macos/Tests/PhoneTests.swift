// Build with Sources/Shared.swift and Sources/Phone.swift. Pass an existing scratch directory.
// All listeners and requests use IPv4 loopback. Text uses detached, in-memory items only.
import AppKit
import Darwin
import Foundation
import JavaScriptCore
import Vision

private func check(_ value: Bool, _ message: String) throws {
    if !value { throw QError("Phone test failed — \(message)") }
}

// Exercise the actual inline handlers without opening a browser or touching the
// system clipboard. Each page has its own JavaScript globals.
private func checkPage(_ html: String, setup: String, verify: String) throws {
    guard let context = JSContext(), let tag = html.range(of: "<script nonce="),
          let opening = html[tag.upperBound...].firstIndex(of: ">"),
          let closing = html[opening...].range(of: "</script>") else { throw QError("Missing phone page script") }
    let script = html[html.index(after: opening)..<closing.lowerBound]
    let result = context.evaluateScript("\(setup)\n\(script)\n\(verify)")
    try check(context.exception == nil && result?.toBool() == true,
              "Phone page interaction. \(context.exception?.toString() ?? "")")
}

private final class Fixture {
    private let ready = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private let pending = DispatchSemaphore(value: 0)
    private let dismissed = DispatchSemaphore(value: 0)
    private let transferring = DispatchSemaphore(value: 0)
    private var decisions: [Bool?]
    private(set) var link: PhoneLink!
    private(set) var code: CGImage?
    private(set) var offers = [PhoneOffer]()
    private(set) var progress = [Double]()
    private(set) var text: String?
    private(set) var file: URL?
    private(set) var reason = ""
    private var server: PhoneServer!

    init(_ mode: PhoneTransfer, decisions: [Bool?] = [], lifetime: TimeInterval = 30,
         timeouts: PhoneTimeouts = PhoneTimeouts()) throws {
        self.decisions = decisions
        server = PhoneServer(address: "127.0.0.1", mode: mode, lifetime: lifetime, timeouts: timeouts) { [weak self] event in
            guard let self else { return }
            switch event {
            case let .ready(link, code):
                self.link = link
                self.code = code
                self.ready.signal()
            case .approval(let request):
                if let request {
                    self.offers.append(request)
                    self.pending.signal()
                    if let decision = self.decisions.isEmpty ? false : self.decisions.removeFirst() {
                        self.server.answer(request.id, allow: decision)
                    }
                } else { self.dismissed.signal() }
            case .progress(let fraction):
                self.progress.append(fraction)
                if fraction > 0 && fraction < 1 { self.transferring.signal() }
            case .receivedFile(let url): self.file = url
            case .receivedText(let text): self.text = text
            case .ended(let reason):
                self.reason = reason
                self.ready.signal()
                self.finished.signal()
            default: break
            }
        }
        server.start()
        try check(ready.wait(timeout: .now() + 8) == .success && link != nil, "Listener startup. \(reason)")
        try check(code != nil, "QR rendering")
    }

    func wait(stop: Bool = false) throws {
        if stop { server.stop() }
        try check(finished.wait(timeout: .now() + 5) == .success, "Listener shutdown")
    }

    func waitForOffer() throws -> PhoneOffer {
        guard pending.wait(timeout: .now() + 4) == .success, let offer = offers.last else {
            throw QError("Timed out waiting for an approval request")
        }
        return offer
    }

    func answer(_ id: UUID, allow: Bool) { server.answer(id, allow: allow) }

    func waitForDismissal() throws {
        try check(dismissed.wait(timeout: .now() + 4) == .success, "A withdrawn request releases the approval dialog")
    }

    func waitForProgress() throws {
        try check(transferring.wait(timeout: .now() + 4) == .success, "A transfer started")
    }

    deinit { server?.stop() }

    struct Response {
        let status: Int
        let headers: String
        let data: Data
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    func request(_ route: String = "", _ method: String = "GET", headers: [String] = [],
                 body: Data = Data(), host: String? = nil, usePrefix: Bool = true,
                 declared: Int? = nil) throws -> Response {
        let file = try begin(route, method, headers: headers, body: body, host: host,
                             usePrefix: usePrefix, declared: declared)
        shutdown(file.fileDescriptor, SHUT_WR)
        return try response(file)
    }

    // Keep the connection open for consent, backpressure and cancellation checks.
    func begin(_ route: String, _ method: String, headers: [String] = [], body: Data = Data(),
               host: String? = nil, usePrefix: Bool = true, declared: Int? = nil,
               slowReader: Bool = false) throws -> FileHandle {
        guard let url = URLComponents(string: link.url), url.host == "127.0.0.1", let port = url.port else {
            throw QError("Expected loopback link")
        }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw QError("Cannot create loopback test socket") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        if slowReader {
            var size: Int32 = 4096
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = inet_addr("127.0.0.1")
        local.sin_port = UInt16(port).bigEndian
        let ok = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if ok != 0 { throw QError("Listener closed") }
        let path = (usePrefix ? url.percentEncodedPath : "/") + route
        let fields = ["\(method) \(path) HTTP/1.1", "Host: " + (host ?? "127.0.0.1:\(port)"),
                      "Content-Length: \(declared ?? body.count)", "Connection: close"] + headers
        let head = fields.joined(separator: "\r\n") + "\r\n\r\n"
        try file.write(contentsOf: Data(head.utf8) + body)
        return file
    }

    func response(_ file: FileHandle) throws -> Response {
        defer { try? file.close() }
        let result = try file.readToEnd() ?? Data()
        guard let end = result.range(of: Data("\r\n\r\n".utf8)) else {
            throw QError("Missing HTTP response")
        }
        let raw = String(decoding: result[..<end.lowerBound], as: UTF8.self)
        let parts = raw.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { throw QError("Missing status") }
        return Response(status: status, headers: raw, data: Data(result[end.upperBound...]))
    }

    func beginOffer(_ size: Int, name: String = "Text") throws -> FileHandle {
        try begin("offer", "POST", headers: [
            "X-Quant-Code: 126450", "X-Quant-Name: " + name, "X-Quant-Size: \(size)"
        ])
    }

    func offer(_ size: Int, name: String = "Text") throws -> Response {
        try response(beginOffer(size, name: name))
    }

    func verifyProgress() throws {
        try check(progress.last == 1 && progress.count > 1, "Complete transfer progress")
        try check(zip(progress, progress.dropFirst()).allSatisfy { $0 < $1 }, "Monotonic progress")
    }
}

@main
struct PhoneTests {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            try run()
            print("Phone, file link and clipboard loopback tests passed")
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }

    static func run() throws {
        guard CommandLine.arguments.count == 2 else { throw QError("Pass an existing scratch directory") }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("PhoneTests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let output = root.appendingPathComponent("received", isDirectory: true)
        UserDefaults.standard.setVolatileDomain(["outputDirectory": output.path], forName: UserDefaults.argumentDomain)
        try check(Q.outputDirectory.standardizedFileURL == output.standardizedFileURL, "Test output location")
        let bytes = Data((0..<550_123).map { UInt8(truncatingIfNeeded: $0) })
        let file = root.appendingPathComponent("R&D <demo> ☀.txt")
        try bytes.write(to: file)
        let empty = root.appendingPathComponent("zero.dat")
        try Data().write(to: empty)

        do {
            let item = try Fixture(.files([file], oneUse: true))
            let qr = VNDetectBarcodesRequest()
            qr.symbologies = [.qr]
            try VNImageRequestHandler(cgImage: item.code!).perform([qr])
            try check(qr.results?.first?.payloadStringValue == item.link.url, "QR exact URL")
            let page = try item.request()
            try check(page.status == 200 && page.text.contains("R&amp;D &lt;demo&gt;"), "Escaped landing page")
            try checkPage(page.text, setup: """
                const action = {disabled:false}, notice = {};
                const entry = {querySelector:() => action};
                const document = {querySelector:() => entry, getElementById:() => notice};
                """, verify: """
                function submit() {
                    let allowed = true;
                    entry.onsubmit({preventDefault:() => { allowed = false; }});
                    return allowed;
                }
                submit() && action.disabled && !submit() && !!notice.textContent
                """)
            try check(page.headers.contains("Cache-Control: no-store"), "No cache")
            try check(try item.request("download/0").status == 404, "GET previews cannot consume a download")
            try check(try item.request(host: "example.invalid").status == 404, "Host restriction")
            try check(try item.request(usePrefix: false).status == 404, "Token scope")
            try check(try item.request("download/0", "POST", headers: ["Origin: http://example.invalid"]).status == 404, "Origin scope")
            try check(try item.request(headers: ["Content-Length: 0"]).status == 400, "Duplicate length")
            try check(try item.request("download/1", "POST").status == 404, "Only selected file")
            let transfer = try item.request("download/0", "POST")
            try check(transfer.status == 200 && transfer.data == bytes, "Streamed response")
            try check(transfer.headers.contains("Content-Disposition: attachment"), "Force download")
            try item.wait()
            try check((try? item.request("download/0", "POST")) == nil, "Single-use link closed")
        }
        do {
            let item = try Fixture(.files([empty, file], oneUse: false))
            try check(try item.request("download/0", "POST").data.isEmpty, "Empty file")
            try check(try item.request("download/1", "POST").data == bytes, "Second file")
            try check(try item.request("download/1", "POST").data == bytes, "Repeatable phone download")
            let writer = try FileHandle(forWritingTo: file)
            try writer.truncate(atOffset: 3)
            try writer.close()
            try check(try item.request("download/1", "POST").status == 410, "Changed source")
            try item.wait(stop: true)
        }
        do {
            let item = try Fixture(.text("Hi</textarea><script>&"), lifetime: 1)
            let start = ProcessInfo.processInfo.systemUptime
            let page = try item.request()
            try check(page.text.contains("Hi&lt;/textarea&gt;&lt;script&gt;&amp;"), "Escaped text")
            try check(try item.offer(2).status == 404, "Send-only session")
            try item.wait()
            try check(item.reason.contains("expired") && (try? item.request()) == nil, "Expiry")
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            try check((0.7...4).contains(elapsed), "One-second link lifetime")
        }
        do {
            let item = try Fixture(.receiveText, decisions: [false, true])
            let text = "Héllo ✅\nExact bytes."
            let data = Data(text.utf8)
            try check(try item.offer(PhoneTransfer.maxText + 1).status == 413, "Text limit")
            try check(try item.offer(data.count).status == 403, "Local refusal")
            let grant = try item.offer(data.count)
            try check(grant.status == 200 && !grant.text.isEmpty, "Explicit local grant")
            let invalid = try item.request("upload", "POST", headers: ["X-Quant-Approval: invalid"], body: data)
            try check(invalid.status == 400, "Wrong approval code")
            let headers = ["X-Quant-Approval: " + grant.text]
            try check(try item.request("upload", "POST", headers: headers, body: Data([1])).status == 400, "Exact approved size")
            try check(try item.request("upload", "POST", headers: headers, body: data).status == 200, "Approved text upload")
            try item.wait()
            try check(item.text == text && item.offers.count == 2 && item.file == nil, "Exact text without file")
            try check(!fm.fileExists(atPath: output.path), "No unapproved writes")
        }
        do {
            let item = try Fixture(.receiveFile, decisions: [true])
            let grant = try item.offer(bytes.count, name: "partial.txt")
            _ = try? item.request("upload", "POST", headers: ["X-Quant-Approval: " + grant.text],
                                  body: bytes.prefix(32), declared: bytes.count)
            try item.wait()
            try check(!fm.fileExists(atPath: output.path) && item.file == nil, "Incomplete body leaves no output")
        }
        do {
            let item = try Fixture(.receiveFile, decisions: [true])
            try check(try item.offer(PhoneTransfer.maxUpload + 1).status == 413, "File size limit")
            let grant = try item.offer(bytes.count, name: "..%2Ffolder%2Fsample.command")
            let upload = try item.request("upload", "POST", headers: ["X-Quant-Approval: " + grant.text], body: bytes)
            try item.wait()
            try check(upload.status == 200, "File upload. \(item.reason)")
            guard let saved = item.file else { throw QError("Missing file") }
            try check(saved.deletingLastPathComponent().path == output.path && saved.pathExtension == "download", "Safe output filename")
            try check(item.offers.first?.name == "sample.command" && item.offers.first?.code == "126450", "Approval details")
            try check(try Data(contentsOf: saved) == bytes, "Full upload")
            let metadata = try saved.resourceValues(forKeys: [.quarantinePropertiesKey])
            try check(metadata.quarantineProperties != nil, "Quarantine metadata")
        }
        try fileLinks(root)
        try receiveFiles(output)
        try consentAndCancellation(output)
        try clipboard()
    }

    static func payload() -> Data {
        // Blocks have distinct sizes and values so a skipped, duplicated or reordered
        // read will be caught even when the total byte count still matches.
        var result = Data()
        for index in 0..<97 {
            result.append(Data(repeating: UInt8(truncatingIfNeeded: index * 31), count: 23_021 + index))
        }
        return result
    }

    static func fileLinks(_ root: URL) throws {
        let name = String(repeating: "long-name-", count: 20) + "notes.txt"
        let original = root.appendingPathComponent(name)
        let bytes = payload()
        try bytes.write(to: original)
        let item = try Fixture(.files([original], oneUse: true))
        // Replace the path after the user chose it. Only the pinned file may be sent.
        try Data(repeating: 1, count: bytes.count).write(to: original, options: .atomic)
        let result = try item.request("download/0", "POST")
        try item.wait()
        try check(result.data == bytes, "Opening a link never resolves a replaced file path")
        try check(result.headers.contains("filename*=UTF-8''" + name), "Download keeps the full file extension")
        try item.verifyProgress()

        let large = root.appendingPathComponent("slow-reader.bin")
        try Data(repeating: 0xb7, count: 12 * 1_048_576).write(to: large)
        let single = try Fixture(.files([large], oneUse: true))
        let active = try single.begin("download/0", "POST", slowReader: true)
        try single.waitForProgress()
        try check(try single.request("download/0", "POST").status == 410, "Only one concurrent downloader")
        try active.close()
        try single.wait()
        try check(single.reason.contains("interrupted"), "Disconnect interrupts the transfer")
        try check((try? single.request()) == nil, "Interrupted one-use download cannot be repeated")
        print("filelink: QR, \(bytes.count) original bytes, long filename, concurrent request and interrupted single-use download passed")
    }

    static func receiveFiles(_ output: URL) throws {
        let name = String(repeating: "letter-", count: 30) + "report.txt"
        let original = output.appendingPathComponent(name)
        let existing = Data("Do not overwrite".utf8)
        try existing.write(to: original)
        let bytes = payload()
        let item = try Fixture(.receiveFile, decisions: [true])
        let grant = try item.offer(bytes.count, name: name)
        let result = try item.request("upload", "POST", headers: ["X-Quant-Approval: " + grant.text], body: bytes)
        try item.wait()
        try check(result.status == 200 && item.offers.first?.name == name, "Approval shows the complete name")
        guard let file = item.file else { throw QError("Missing long-name upload") }
        try check(file.pathExtension == "txt" && file != original, "Long filename retains recognized type")
        try check(try Data(contentsOf: original) == existing, "Other files left intact")
        try check(try Data(contentsOf: file) == bytes, "Every received byte matches")
        try item.verifyProgress()

        // A shorter prefix could end in a recognized suffix even though the full name does not.
        let unusual = try Fixture(.receiveFile, decisions: [true])
        let doubleSuffix = String(repeating: "a", count: 176) + ".txt.example"
        let token = try unusual.offer(1, name: doubleSuffix)
        let upload = try unusual.request("upload", "POST", headers: ["X-Quant-Approval: " + token.text], body: Data([3]))
        try unusual.wait()
        try check(upload.status == 200 && unusual.file?.pathExtension == "download", "Use the final extension only")

        let empty = try Fixture(.receiveFile, decisions: [false, true])
        try check(try empty.offer(0, name: "empty.txt").status == 403, "Empty file still requires consent")
        let approval = try empty.offer(0, name: "empty.txt")
        try check(approval.status == 200, "Approve an empty file")
        let reply = try empty.request("upload", "POST", headers: ["X-Quant-Approval: " + approval.text])
        try empty.wait()
        guard let saved = empty.file else { throw QError("Missing approved empty file") }
        try check(try Data(contentsOf: saved).isEmpty, "Save an approved zero-byte file")
        try check(reply.status == 200 && empty.progress == [1], "Empty file reports completion")
        print("phone: \(bytes.count) received bytes, suffix retention, no overwrite and approved empty file passed")
    }

    static func consentAndCancellation(_ output: URL) throws {
        let fm = FileManager.default
        let before = try Set(fm.contentsOfDirectory(atPath: output.path))
        // A sender can close or refresh the page before the Mac responds. A
        // delayed click on that first dialog must not approve the second offer.
        let retry = try Fixture(.receiveFile, decisions: [nil, nil])
        let lost = try retry.beginOffer(100, name: "closed.txt")
        let withdrawn = try retry.waitForOffer()
        try lost.close()
        try retry.waitForDismissal()
        let replacement = try retry.beginOffer(200, name: "replacement.txt")
        let renewed = try retry.waitForOffer()
        retry.answer(withdrawn.id, allow: true)
        retry.answer(renewed.id, allow: false)
        try check(try retry.response(replacement).status == 403, "Immediate retry requires a fresh decision")
        try retry.wait(stop: true)

        let windows = PhoneTimeouts(consent: 0.4, approval: 0.4)
        let item = try Fixture(.receiveFile, decisions: [nil, nil, true, false], timeouts: windows)
        let first = try item.beginOffer(100, name: "first.txt")
        let previous = try item.waitForOffer()
        try check(try item.offer(100).status == 409, "Pending consent cannot be replaced")
        Thread.sleep(forTimeInterval: 0.46)
        let second = try item.beginOffer(100, name: "second.txt")
        try check(try item.response(first).status == 408, "Unanswered request expired")
        let next = try item.waitForOffer()
        item.answer(previous.id, allow: true)
        item.answer(next.id, allow: false)
        try check(try item.response(second).status == 403, "Stale approval cannot authorize a different request")
        let grant = try item.offer(4)
        try check(grant.status == 200, "Grant a short-lived approval")
        Thread.sleep(forTimeInterval: 0.46)
        let stale = try item.request("upload", "POST", headers: ["X-Quant-Approval: " + grant.text], body: Data("late".utf8))
        try check(stale.status == 400, "Expired grant cannot upload")
        try check(try item.offer(4).status == 403, "An expired grant releases the slot immediately")
        try item.wait(stop: true)

        for cancel in [true, false] {
            let limits = cancel ? PhoneTimeouts() : PhoneTimeouts(inactivity: 0.3)
            let phone = try Fixture(.receiveFile, decisions: [true], timeouts: limits)
            let grant = try phone.offer(500_000, name: "unfinished.txt")
            let socket = try phone.begin("upload", "POST", headers: ["X-Quant-Approval: " + grant.text],
                                         body: Data(repeating: 21, count: 64_000), declared: 500_000)
            defer { try? socket.close() }
            try phone.waitForProgress()
            let start = ProcessInfo.processInfo.systemUptime
            try phone.wait(stop: cancel)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if cancel {
                try check(elapsed < 2 && phone.reason.contains("stopped"), "Explicit stop cancels a live upload")
            } else {
                try check((0.15...4).contains(elapsed) && phone.reason.contains("interrupted"), "Stalled upload timed out")
            }
            try check(phone.file == nil && (try? phone.request()) == nil, "No result or open listener after interruption")
        }
        try check(try Set(fm.contentsOfDirectory(atPath: output.path)) == before, "No partial writes on cancellation")
        print("phone: consent, disconnected sender, stale approval, immediate retry, cancellation and stalled transfer timeout passed")
    }

    static func clipboard() throws {
        let prefix = "\nPaste < & \" </textarea> > e\u{301} / é\t🧭\n第二行\n"
        let message = prefix + String(repeating: "Z", count: PhoneTransfer.maxText - prefix.utf8.count)
        let bytes = Data(message.utf8)
        let source = NSPasteboardItem()
        guard source.setString(message, forType: .string), let chosen = source.string(forType: .string) else {
            throw QError("Cannot create isolated clipboard item")
        }
        let outgoing = try Fixture(.text(chosen))
        _ = source.setString("Changed after starting", forType: .string)
        let html = try outgoing.request().text
        guard let opening = html.range(of: "aria-label=\"Shared text\">\n"),
              let closing = html.range(of: "</textarea>"), opening.upperBound <= closing.lowerBound else {
            throw QError("Text area missing")
        }
        let escaped = html[opening.upperBound..<closing.lowerBound]
        let xml = try XMLDocument(xmlString: "<text>\(escaped)</text>", options: .nodeLoadExternalEntitiesNever)
        let decoded = xml.rootElement()?.stringValue ?? ""
        try check(Data(decoded.utf8) == bytes, "Selected clipboard snapshot survives HTML entity decoding")
        try outgoing.wait(stop: true)

        // HTML parsing changes CR, CRLF and NUL. The full copy action must
        // have the original bytes available without exposing raw script text.
        let multiline = "\u{feff}Résumé\r\n東京\r\0</script>\n📝"
        let raw = Data(multiline.utf8)
        let paste = NSPasteboardItem()
        guard paste.setString(multiline, forType: .string), let data = paste.data(forType: .string),
              let selected = String(validating: data, as: UTF8.self) else { throw QError("Missing UTF-8 paste") }
        let exact = try Fixture(.text(selected))
        let special = try exact.request().text
        let payload = Data(multiline.utf8).base64EncodedString()
        let json = String(decoding: try JSONEncoder().encode(multiline), as: UTF8.self)
        try checkPage(special, setup: """
            const nodes = {note:{selectionStart:0, selectionEnd:1}, copy:{}};
            const document = {getElementById:id => nodes[id]};
            function atob(value) {
                if (value !== '\(payload)') throw Error('Copy payload changed');
                return String.fromCharCode(\(multiline.utf8.map(String.init).joined(separator: ",")));
            }
            class TextDecoder {
                decode(bytes) {
                    return decodeURIComponent(Array.from(bytes, b => '%' + b.toString(16).padStart(2,'0')).join(''));
                }
            }
            """, verify: """
            let copied = null, prevented = false;
            const event = {clipboardData:{setData:(type,value) => { copied = value; }},
                           preventDefault:() => { prevented = true; }};
            nodes.note.oncopy(event);
            const untouched = copied === null && !prevented;
            nodes.note.selectionEnd = nodes.note.value.length;
            nodes.note.oncopy(event);
            untouched && prevented && copied === \(json)
            """)
        try check(!special.contains(multiline), "Text cannot close the page script")
        try exact.wait(stop: true)

        let pasted = try Fixture(.receiveText, decisions: [true])
        // Record the browser's payload, then stop at local size validation.
        // A subsequent edit must discard the paste snapshot.
        try checkPage(try pasted.request().text, setup: """
            const field = {tagName:'TEXTAREA', selectionStart:0, selectionEnd:0, value:''};
            const nodes = {input:field, send:{}, status:{}}, payloads = [];
            const document = {getElementById:id => nodes[id] || {}};
            class Blob { constructor(parts) { payloads.push(parts[0]); this.size = 0; } }
            """, verify: """
            field.onpaste({clipboardData:{getData:() => 'first\\r\\nsecond'}});
            field.value = 'first\\nsecond';
            field.oninput();
            nodes.send.onclick();
            field.value = 'edited';
            field.oninput();
            nodes.send.onclick();
            payloads[0] === 'first\\r\\nsecond' && payloads[1] === 'edited'
            """)
        let approval = try pasted.offer(raw.count)
        let uploaded = try pasted.request("upload", "POST", headers: ["X-Quant-Approval: " + approval.text], body: raw)
        try pasted.wait()
        let copy = NSPasteboardItem()
        try check(uploaded.status == 200 && copy.setString(pasted.text ?? "", forType: .string)
                  && copy.data(forType: .string) == raw, "Leading BOM and line endings survive incoming UTF-8")

        let incoming = try Fixture(.receiveText, decisions: [true])
        try check(try incoming.offer(0).status == 413, "Empty text is not an empty file")
        let grant = try incoming.offer(bytes.count)
        let response = try incoming.request("upload", "POST", headers: ["X-Quant-Approval: " + grant.text], body: bytes)
        try incoming.wait()
        guard response.status == 200, let received = incoming.text else { throw QError("Missing approved text") }
        let destination = NSPasteboardItem()
        try check(destination.setString(received, forType: .string), "Copy to detached pasteboard item")
        try check(Data((destination.string(forType: .string) ?? "").utf8) == bytes, "Exact Unicode round trip")
        let malformed = try Fixture(.receiveText, decisions: [true])
        let invalid = Data([0xc3, 0x28])
        let token = try malformed.offer(invalid.count)
        let refused = try malformed.request("upload", "POST", headers: ["X-Quant-Approval: " + token.text], body: invalid)
        try malformed.wait()
        try check(refused.status == 400 && malformed.text == nil, "Invalid UTF-8 rejected")
        print("clipboard: \(bytes.count) UTF-8 bytes, detached items, HTML escaping, frozen snapshot, invalid UTF-8 rejection and expiry passed")
    }
}
