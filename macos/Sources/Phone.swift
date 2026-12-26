import AppKit
import CoreImage.CIFilterBuiltins
import Darwin
import Network
import SwiftUI
import UniformTypeIdentifiers

// Each session has a single direction. Editing the selection requires a new link.
struct PhonePanel: View {
    let id: String
    @StateObject private var model = PhoneModel()
    @State private var receive = false
    @State private var files = [URL]()
    @State private var draft = ""
    @State private var addresses = [String]()
    @State private var address = ""
    @Environment(\.scenePhase) private var scenePhase

    private var clipboard: Bool { id == "clipboard" }
    private var oneUse: Bool { id == "filelink" }
    private var ready: Bool {
        guard !address.isEmpty else { return false }
        if receive { return true }
        return clipboard ? !draft.isEmpty && draft.utf8.count <= PhoneTransfer.maxText : !files.isEmpty
    }
    private var summary: String {
        if receive { return clipboard ? "Receive one message" : "Receive one file" }
        if clipboard { return "Sharing text · \(draft.utf8.count.formatted()) bytes" }
        if let file = files.first, files.count == 1 {
            return (oneUse ? "One download · " : "Sharing · ") + file.lastPathComponent
        }
        return "Sharing \(files.count) files"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.active {
                activeSession
            } else {
                if !oneUse {
                    Picker("Direction", selection: $receive) {
                        Text("Send from Mac").tag(false)
                        Text("Receive on Mac").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: receive) { model.clearResult() }
                }
                if receive {
                    Text(clipboard
                         ? "Approve one message of up to 64 KiB. You can review it before copying it."
                         : "Approve one file of up to 64 MiB. It will be saved in your QUANT output folder.")
                        .foregroundStyle(.secondary)
                    if !clipboard {
                        Text(Q.outputDirectory.path).font(.caption).textSelection(.enabled)
                        Text("Unrecognized file types are saved with a .download extension.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if clipboard {
                    textSelection
                } else {
                    fileSelection
                }
                HStack {
                    if addresses.isEmpty {
                        Text("Join a private Wi-Fi or Ethernet network with IPv4.").foregroundStyle(.secondary)
                    } else {
                        Picker("Local IP", selection: $address) {
                            ForEach(addresses, id: \.self) { Text($0).tag($0) }
                        }.fixedSize()
                    }
                    Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    Spacer()
                    Button(oneUse ? "Create one-time link" : receive ? "Start receiving" : "Start sharing") {
                        let mode: PhoneTransfer
                        if receive {
                            mode = clipboard ? .receiveText : .receiveFile
                        } else {
                            mode = clipboard ? .text(draft) : .files(files, oneUse: oneUse)
                        }
                        model.start(address: address, mode: mode)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready)
                }
            }

            if !model.status.isEmpty {
                Text(model.status).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let file = model.receivedFile {
                HStack {
                    Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Show in Finder") { Q.reveal(file) }
                }
            }
            if let message = model.receivedText {
                GroupBox {
                    ScrollView {
                        Text(verbatim: message).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 140)
                }
                Button("Copy received text", systemImage: "doc.on.doc") {
                    Q.copy(message)
                    model.status = "Text copied."
                }
            }
            Divider()
            Label("Use a trusted local network. HTTP is unencrypted. Anyone with the link on this network can open it.", systemImage: "network")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            Text("Links last up to 10 minutes. Leaving this tool stops all transfers.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear(perform: refresh)
        .onDisappear { model.stop() }
        .onChange(of: scenePhase) { if scenePhase == .background { model.stop() } }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            model.stop()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in model.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in model.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.stop() }
    }

    private func refresh() {
        addresses = PhoneNetwork.addresses()
        if !addresses.contains(address) { address = addresses.first ?? "" }
    }

    @ViewBuilder private var fileSelection: some View {
        HStack {
            Button(oneUse ? "Choose file…" : "Choose files…", systemImage: "folder") {
                Q.pickFiles([.data], multiple: !oneUse) { chosen in
                    model.clearResult()
                    guard chosen.count <= PhoneTransfer.maxFiles else {
                        model.status = "Select up to eight files."
                        return
                    }
                    files = chosen
                }
            }
            Text(oneUse ? "Up to 2 GiB. The first download uses the link, even if interrupted." : "Up to eight files, 2 GiB each.")
                .foregroundStyle(.secondary)
        }
        ForEach(files, id: \.self) { file in
            HStack {
                Label(file.lastPathComponent, systemImage: "doc").lineLimit(1).truncationMode(.middle).help(file.path)
                Spacer()
                Button("Remove", systemImage: "xmark.circle") { files.removeAll { $0 == file } }
                    .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder private var textSelection: some View {
        HStack {
            Button("Paste text", systemImage: "doc.on.clipboard") {
                // The string accessor strips a leading UTF-8 byte order mark.
                guard let data = NSPasteboard.general.data(forType: .string), !data.isEmpty else {
                    model.status = "The clipboard does not contain text."
                    return
                }
                guard data.count <= PhoneTransfer.maxText else {
                    model.status = "Choose up to 64 KiB of text."
                    return
                }
                guard let text = String(validating: data, as: UTF8.self) else {
                    model.status = "The clipboard text is not valid UTF-8."
                    return
                }
                draft = text
                model.clearResult()
            }
            Button("Clear") { draft = ""; model.clearResult() }.disabled(draft.isEmpty)
            Spacer()
            Text("\(draft.utf8.count) / 65,536 bytes")
                .foregroundStyle(draft.utf8.count > PhoneTransfer.maxText ? Color.red : Color.secondary)
        }
        GroupBox {
            TextEditor(text: $draft).scrollContentBackground(.hidden).frame(height: 110)
                .accessibilityLabel("Text to share")
                .overlay(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text("Type or paste text to share.").foregroundStyle(.secondary)
                            .padding(.horizontal, 6).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
        }
        Text("Only the text above will be shared. Remove sensitive information first.").foregroundStyle(.secondary)
    }

    @ViewBuilder private var activeSession: some View {
        HStack(spacing: 18) {
            if let code = model.code {
                Image(decorative: code, scale: 1).interpolation(.none).resizable().frame(width: 174, height: 174)
                    .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("QR code for the local link")
            }
            VStack(alignment: .leading, spacing: 12) {
                if let link = model.link {
                    Text("Scan with your phone on the same network.").font(.headline)
                    Text(verbatim: summary).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(summary)
                    Text(verbatim: link.url).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text("Expires in")
                        Text(link.expiry, style: .timer).monospacedDigit()
                    }.foregroundStyle(.secondary)
                } else {
                    ProgressView("Starting local link…")
                }
                HStack {
                    if let link = model.link {
                        Button("Copy link", systemImage: "doc.on.doc") {
                            Q.copy(link.url)
                            model.status = "Link copied."
                        }
                    }
                    Button("Stop", role: .destructive) { model.stop() }
                }
            }
        }
        if let offer = model.offer {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Check the code on the sending device").font(.headline)
                    Text(offer.code).font(.title2.monospaced().bold()).textSelection(.enabled)
                    let size = ByteCountFormatter.string(fromByteCount: Int64(offer.size), countStyle: .file)
                    Text(verbatim: "\(offer.peer)  ·  \(offer.name)  ·  \(size)")
                        .lineLimit(4).truncationMode(.middle).textSelection(.enabled)
                        .help("\(offer.name) · \(offer.size.formatted()) bytes")
                    HStack {
                        Button("Decline", role: .destructive) { model.answer(offer, allow: false) }
                        Button("Allow once") { model.answer(offer, allow: true) }.buttonStyle(.borderedProminent)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
        }
        if let fraction = model.progress { ProgressView(value: fraction) }
    }
}

enum PhoneTransfer {
    case files([URL], oneUse: Bool)
    case text(String)
    case receiveFile, receiveText

    static let maxFiles = 8
    static let maxText = 64 * 1024
    static let maxUpload = 64 * 1024 * 1024

    var incomingLimit: Int? {
        switch self {
        case .receiveFile: return Self.maxUpload
        case .receiveText: return Self.maxText
        default: return nil
        }
    }

    var receivesText: Bool {
        if case .receiveText = self { return true }
        return false
    }

    var singleUse: Bool {
        if case .files(_, let once) = self { return once }
        return incomingLimit != nil
    }
}

struct PhoneLink {
    let url: String
    let expiry: Date

    func qrImage() -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)) else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: image.extent)
    }
}

struct PhoneOffer {
    let id = UUID()
    let peer: String
    let code: String
    let name: String
    let size: Int
}

enum PhoneEvent {
    case ready(PhoneLink, CGImage?)
    case approval(PhoneOffer?)
    case status(String)
    case progress(Double)
    case receivedFile(URL)
    case receivedText(String)
    case ended(String)
}

@MainActor private final class PhoneModel: ObservableObject {
    private var server: PhoneServer? { didSet { active = server != nil } }
    @Published var link: PhoneLink?
    @Published var code: CGImage?
    @Published var offer: PhoneOffer?
    @Published var status = ""
    @Published var progress: Double?
    @Published var receivedFile: URL?
    @Published var receivedText: String?
    private var generation = UUID()
    @Published private(set) var active = false

    func clearResult() {
        receivedText = nil
        receivedFile = nil
        status = ""
    }

    func start(address: String, mode: PhoneTransfer) {
        guard !active else { return }
        clearResult()
        let current = UUID()
        generation = current
        let server = PhoneServer(address: address, mode: mode) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                switch event {
                case let .ready(link, code): self.link = link; self.code = code
                case .approval(let request): self.offer = request
                case .status(let message): self.status = message; self.progress = nil
                case .progress(let value): self.progress = value
                case .receivedFile(let url): self.receivedFile = url
                case .receivedText(let text): self.receivedText = text
                case .ended(let reason): self.stop(reason)
                }
            }
        }
        self.server = server
        server.start()
    }

    func answer(_ request: PhoneOffer, allow: Bool) {
        guard offer?.id == request.id else { return }
        offer = nil
        server?.answer(request.id, allow: allow)
    }

    func stop(_ message: String = "Sharing stopped.") {
        guard let server else { return }
        generation = UUID()
        server.stop()
        self.server = nil
        link = nil
        code = nil
        offer = nil
        progress = nil
        status = message
    }

    deinit { server?.stop() }
}

private enum PhoneNetwork {
    static func isPrivate(_ ip: IPv4Address) -> Bool {
        let b = Array(ip.rawValue)
        return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
    }

    static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        var result = [String]()
        for node in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = node.pointee
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            let bytes = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard let ip = IPv4Address(withUnsafeBytes(of: bytes) { Data($0) }), isPrivate(ip) else { continue }
            let host = ip.rawValue.map(String.init).joined(separator: ".")
            if !result.contains(host) { result.append(host) }
        }
        return result
    }
}

// Keep an open descriptor rather than resolving a path supplied in a later request.
private struct PhoneSource {
    let name: String
    let size: Int
    let file: FileHandle
    private let modified: timespec

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw QError("Could not read \(url.lastPathComponent). Choose a local file.") }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (0...2_147_483_648).contains(info.st_size) else {
            throw QError("Select regular files up to 2 GiB each.")
        }
        name = Self.cleanName(url.lastPathComponent)
        size = Int(info.st_size)
        modified = info.st_mtimespec
    }

    func unchanged() -> Bool {
        var info = stat()
        return fstat(file.fileDescriptor, &info) == 0 && info.st_size == size
            && info.st_mtimespec.tv_sec == modified.tv_sec && info.st_mtimespec.tv_nsec == modified.tv_nsec
    }

    var disposition: String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.")
        let nameASCII = name.unicodeScalars.map { safe.contains($0) ? String($0) : "_" }.joined()
        let encoded = name.addingPercentEncoding(withAllowedCharacters: safe) ?? nameASCII
        return "attachment; filename=\"\(nameASCII)\"; filename*=UTF-8''\(encoded)"
    }

    static func cleanName(_ name: String) -> String {
        let leaf = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
        let reserved = CharacterSet.controlCharacters.union(.newlines).union(.init(charactersIn: "/:\\"))
        let clean = leaf.components(separatedBy: reserved).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ".")))
        // The sender's name is bounded before decoding. Preserve its suffix until
        // after type selection so long names cannot lose or change their extension.
        return clean.isEmpty ? "File" : clean
    }

    static func save(_ data: Data, name: String) throws -> URL {
        let path = name as NSString
        let allowed = Set("jpg jpeg png gif heic heif avif tiff tif bmp webp dng mov mp4 m4v webm mkv avi mp3 m4a flac wav aac ogg pdf txt md csv rtf docx xlsx pptx zip".split(separator: " ").map(String.init))
        let known = allowed.contains(path.pathExtension.lowercased())
        var url = try Q.uniqueOutput(known ? path.deletingPathExtension : name,
                                     ext: known ? path.pathExtension : "download")
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw QError("Could not create a new file in the output folder.") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var values = URLResourceValues()
            values.quarantineProperties = [
                kLSQuarantineAgentNameKey as String: "QUANT",
                kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload,
                kLSQuarantineTimeStampKey as String: Date()
            ]
            try url.setResourceValues(values)
            try output.write(contentsOf: data)
            try output.close()
            return url
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

private struct PhoneRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let length: Int

    init?(_ data: Data) {
        guard let raw = String(data: data, encoding: .ascii) else { return nil }
        let lines = raw.components(separatedBy: "\r\n")
        guard lines.count <= 80, let line = lines.first else { return nil }
        let parts = line.components(separatedBy: " ")
        guard parts.count == 3, ["GET", "POST"].contains(parts[0]), parts[2] == "HTTP/1.1" else { return nil }
        var fields = [String: String]()
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { return nil }
            let key = line[..<separator].lowercased()
            guard !key.isEmpty, fields[key] == nil,
                  key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !value.contains(where: { $0.isNewline || $0.asciiValue == 0 }) else { return nil }
            fields[key] = value
        }
        let size = fields["content-length"] ?? "0"
        guard fields["transfer-encoding"] == nil, fields["expect"] == nil,
              size.allSatisfy(\.isNumber), let length = Int(size) else { return nil }
        method = parts[0]
        path = parts[1]
        headers = fields
        self.length = length
    }
}

private enum PhonePage {
    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func render(mode: PhoneTransfer, sources: [PhoneSource], nonce: String) -> Data {
        let content: String
        switch mode {
        case .files(_, let once):
            let rows = sources.enumerated().map { index, source in
                let size = ByteCountFormatter.string(fromByteCount: Int64(source.size), countStyle: .file)
                return """
                <form action="download/\(index)" method="post">
                <div><strong>\(escape(source.name))</strong><small>\(escape(size))</small></div>
                <button>Download</button></form>
                """
            }.joined()
            let detail = once ? "The first download uses this link, even if interrupted." : "Download one file at a time."
            let title = sources.count == 1 ? "File from Mac" : "Files from Mac"
            // A second navigation can cancel the first POST before the browser
            // hands it to its download manager. A one-use link cannot retry it.
            let guardSubmit = once ? """
            <script nonce="\(nonce)">
            const form = document.querySelector('form'), button = form.querySelector('button');
            form.onsubmit = event => {
                if (button.disabled) { event.preventDefault(); return; }
                button.disabled = true;
                button.textContent = 'Requested';
                document.getElementById('status').textContent =
                    'Check your browser downloads. If the transfer stops, ask for a new link.';
            };
            </script>
            """ : ""
            content = "<h1>\(title)</h1><p id=\"status\" role=\"status\">\(detail)</p>\(rows)\(guardSubmit)"
        case .text(let text):
            // Textarea parsing replaces NUL and normalizes CR/CRLF to LF. Keep
            // an exact payload for full-selection copy only when that matters.
            let original = text.utf8.contains(0) || text.utf8.contains(13)
                ? Data(text.utf8).base64EncodedString() : ""
            content = """
            <h1>Text from Mac</h1><textarea id="note" readonly aria-label="Shared text">
            \(escape(text))</textarea>
            <button id="copy">Copy text</button>
            <p id="status" role="status"></p>
            <script nonce="\(nonce)">
            const note = document.getElementById('note'), encoded = '\(original)';
            if (encoded) {
                const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
                const exact = new TextDecoder('utf-8', {ignoreBOM:true}).decode(bytes);
                note.value = exact;
                note.oncopy = event => {
                    if (event.clipboardData && note.selectionStart === 0 && note.selectionEnd === note.value.length) {
                        event.clipboardData.setData('text/plain', exact);
                        event.preventDefault();
                    }
                };
            }
            document.getElementById('copy').onclick = () => {
                note.focus(); note.select(); note.setSelectionRange(0, note.value.length);
                let ok = false;
                try { ok = document.execCommand('copy'); } catch {}
                document.getElementById('status').textContent = ok ? 'Copied.' : 'Press and hold the text to copy.';
            };
            </script>
            """
        case .receiveFile, .receiveText:
            let isText = mode.receivesText
            let field = isText
                ? #"<textarea id="input" placeholder="Type or paste text" aria-label="Text to send"></textarea>"#
                : #"<input id="input" type="file" aria-label="Choose a file">"#
            let limit = isText ? "Up to 64 KiB of text." : "One file up to 64 MiB."
            content = """
            <h1>Send to Mac</h1><p>\(limit) Confirm the matching code on the Mac before the transfer starts.</p>
            \(field)
            <button id="send">Request transfer</button>
            <button id="cancel" hidden>Cancel request</button>
            <div id="meter" hidden>
            <progress id="progress" max="100" aria-label="Upload progress"></progress>
            <span id="percentage" aria-hidden="true"></span></div>
            <p id="status" role="status"></p>
            <script nonce="\(nonce)">
            const input = document.getElementById('input'), send = document.getElementById('send');
            const statusLine = document.getElementById('status');
            const cancel = document.getElementById('cancel'), progress = document.getElementById('progress');
            const meter = document.getElementById('meter'), label = document.getElementById('percentage');
            const text = input.tagName === 'TEXTAREA';
            let pasted = null;
            if (text) {
                // Keep CRLF only for an unedited full-field paste. Partial
                // replacements and edits always send the text under review.
                input.onpaste = event => {
                    pasted = null;
                    if (input.selectionStart !== 0 || input.selectionEnd !== input.value.length) return;
                    const raw = event.clipboardData?.getData('text/plain');
                    if (raw?.includes('\\r')) pasted = {raw, shown:raw.replace(/\\r\\n?/g, '\\n')};
                };
                input.oninput = () => { if (pasted && pasted.shown !== input.value) pasted = null; };
            }
            function upload(item, token, signal) {
                return new Promise((resolve, reject) => {
                    const request = new XMLHttpRequest();
                    request.upload.onprogress = event => {
                        if (!event.lengthComputable || !event.total) return;
                        const percent = Math.floor(100 * event.loaded / event.total);
                        if (!meter.hidden && percent === progress.value) return;
                        meter.hidden = false;
                        progress.value = percent;
                        label.textContent = percent + '%';
                        if (percent === 100) statusLine.textContent = 'Waiting for confirmation…';
                    };
                    const failed = () => reject(Error('Transfer interrupted. Check your Mac before trying a new link.'));
                    request.onload = () => request.status === 200 ? resolve() : failed();
                    request.onerror = request.ontimeout = request.onabort = failed;
                    request.open('POST', 'upload');
                    request.setRequestHeader('X-Quant-Approval', token);
                    request.timeout = 600000;
                    signal.addEventListener('abort', () => request.abort(), {once:true});
                    request.send(item);
                });
            }
            send.onclick = async () => {
                const item = text ? new Blob([pasted?.shown === input.value ? pasted.raw : input.value]) : input.files[0];
                if (!item || (text && !item.size) || item.size > \(mode.incomingLimit ?? 0)) {
                    statusLine.textContent = text ? 'Enter text up to 64 KiB.' : 'Choose a file up to 64 MiB.';
                    return;
                }
                send.disabled = input.disabled = true;
                const controller = new AbortController();
                const signal = controller.signal;
                cancel.onclick = () => controller.abort();
                cancel.textContent = 'Cancel request';
                cancel.hidden = false;
                let approved = false;
                try {
                    const value = crypto.getRandomValues(new Uint32Array(1))[0];
                    const code = String(100000 + (value % 900000));
                    statusLine.textContent = 'Check code ' + code + ' on your Mac and allow once.';
                    statusLine.scrollIntoView({block:'nearest'});
                    const approval = await fetch('offer', {method:'POST', signal, headers:{
                        'X-Quant-Code':code, 'X-Quant-Size':String(item.size),
                        'X-Quant-Name':encodeURIComponent(text ? 'Text' : item.name)
                    }});
                    if (approval.status === 409) throw Error('A request is already open. Check your Mac and try again.');
                    if (!approval.ok) throw Error('Request declined or expired. Try again on your Mac.');
                    const token = await approval.text();
                    if (signal.aborted) throw Error('Cancelled');
                    approved = true;
                    cancel.textContent = 'Cancel transfer';
                    statusLine.textContent = 'Sending…';
                    await upload(item, token, signal);
                    statusLine.textContent = 'Received on the Mac. You can close this page.';
                    pasted = null;
                    input.value = '';
                } catch (error) {
                    if (signal.aborted) {
                        statusLine.textContent = approved ? 'Transfer stopped. Check your Mac before trying a new link.'
                                                          : 'Request cancelled. You can try again.';
                    } else {
                        statusLine.textContent = error.message || 'Check the link and try again.';
                    }
                    input.disabled = false;
                    send.disabled = approved;
                } finally {
                    meter.hidden = cancel.hidden = true;
                    cancel.onclick = null;
                }
            };
            </script>
            """
        }
        return Data("""
        <!doctype html><html lang="en"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>QUANT · Local transfer</title><style>
        *{box-sizing:border-box}body{color-scheme:dark;max-width:36rem;margin:auto;padding:2rem 1rem;background:#111719;color:#f8faf9;
        font:16px/1.5 system-ui,sans-serif;overflow-wrap:anywhere}header{font-weight:750;color:#7fe0bf;letter-spacing:.08em}
        main{background:#1b2326;border:1px solid #334044;border-radius:20px;margin-top:1.2rem;padding:1.2rem}
        h1{font-size:1.45rem;margin:0}p,small,footer{display:block;color:#bbc8c9}footer{margin-top:1rem;font-size:.85rem}
        form{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:1rem 0;border-top:1px solid #394245}
        form div{min-width:0}button,input,textarea{font:inherit}button{background:#7fe0bf;color:#112620;font-weight:650;
        padding:.75rem 1rem;border:none;border-radius:.75rem;cursor:pointer}button:disabled{opacity:.55}
        #cancel{margin-top:.6rem;background:#304542;color:#ddfff2}
        #meter:not([hidden]){display:flex;gap:.75rem;align-items:center;margin-top:1rem;font-variant-numeric:tabular-nums}
        progress{min-width:0;flex:1;accent-color:#7fe0bf}
        textarea,input{display:block;width:100%;margin:1rem 0;background:#111719;color:inherit;padding:.75rem;
        border:1px solid #465659;border-radius:.75rem}textarea{min-height:10rem}#status{color:#7fe0bf}
        input::file-selector-button{margin-right:.5rem;border:0;border-radius:.45rem;background:#304542;color:#ddfff2;padding:.4rem}
        :focus-visible{outline:2px solid #7fe0bf;outline-offset:3px}
        </style><header>QUANT</header><main>\(content)</main>
        <footer>Local HTTP · Keep QUANT open on the Mac. Use a trusted network.</footer></html>
        """.utf8)
    }
}

private final class PhoneClient {
    let connection: NWConnection
    let peer: String
    var buffer = Data()
    var timeout = DispatchTime.now() + 15
    var percent = -1
    var result: String?
    var saved = false

    init(_ connection: NWConnection, peer: String) {
        self.connection = connection
        self.peer = peer
    }
}

struct PhoneTimeouts {
    var consent: TimeInterval = 45
    var approval: TimeInterval = 20
    var inactivity: TimeInterval = 20
}

// One serial queue owns the listener, all connections, permissions and file handles.
// At most one transfer is in progress. A new server always gets a new capability URL.
final class PhoneServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.quant.phone", qos: .userInitiated)
    private let address: String
    private let mode: PhoneTransfer
    private let lifetime: TimeInterval
    private let timeouts: PhoneTimeouts
    private let publish: (PhoneEvent) -> Void
    private let prefix = "/" + UUID().uuidString.lowercased() + "/"
    private let nonce = UUID().uuidString
    private var host = ""
    private var expiry = Date.distantFuture
    private var deadline = DispatchTime.distantFuture
    private var listener: NWListener?
    private var sources = [PhoneSource]()
    private var page = Data()
    private var clients = [ObjectIdentifier: PhoneClient]()
    private var pending: (offer: PhoneOffer, client: PhoneClient)?
    private var grant: (offer: PhoneOffer, token: String, expiry: DispatchTime)?
    private var transfer: PhoneClient?
    private var ended = false

    init(address: String, mode: PhoneTransfer, lifetime: TimeInterval = 600,
         timeouts: PhoneTimeouts = PhoneTimeouts(), event: @escaping (PhoneEvent) -> Void) {
        self.address = address
        self.mode = mode
        self.lifetime = min(lifetime, 600)
        self.timeouts = timeouts
        publish = event
    }

    func start() {
        queue.async {
            guard self.listener == nil, !self.ended else { return }
            do { try self.listen() } catch { self.end(error.localizedDescription) }
        }
    }

    func stop() { queue.async { self.end("Sharing stopped.") } }

    func answer(_ id: UUID, allow: Bool) {
        queue.async {
            guard self.live() else { return }
            self.expireConsent()
            guard let request = self.pending, request.offer.id == id else { return }
            self.pending = nil
            self.publish(.approval(nil))
            guard allow else {
                self.reject(request.client, "403 Forbidden")
                self.publish(.status("Transfer declined."))
                return
            }
            let token = UUID().uuidString
            self.grant = (request.offer, token, .now() + self.timeouts.approval)
            self.reply(request.client, body: Data(token.utf8))
            self.publish(.status("Approved. Waiting for the transfer…"))
        }
    }

    private func listen() throws {
        guard let ip = IPv4Address(address), PhoneNetwork.isPrivate(ip) || ip == .loopback else {
            throw QError("Choose a private network address.")
        }
        switch mode {
        case .files(let urls, let once):
            guard !urls.isEmpty, urls.count <= (once ? 1 : PhoneTransfer.maxFiles) else {
                throw QError("Choose files before starting.")
            }
            sources = try urls.map(PhoneSource.init)
        case .text(let text):
            guard !text.isEmpty, text.utf8.count <= PhoneTransfer.maxText else {
                throw QError("Choose up to 64 KiB of text.")
            }
        default: break
        }
        page = PhonePage.render(mode: mode, sources: sources, nonce: nonce)
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.includePeerToPeer = false
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.ended else { return }
            switch state {
            case .ready:
                guard let port = self.listener?.port, self.host.isEmpty else { return }
                self.host = self.address + ":" + String(port.rawValue)
                self.expiry = Date().addingTimeInterval(self.lifetime)
                self.deadline = .now() + self.lifetime
                let link = PhoneLink(url: "http://" + self.host + self.prefix, expiry: self.expiry)
                self.publish(.ready(link, link.qrImage()))
                self.tick()
            case .failed(let error), .waiting(let error):
                self.end("Cannot start the local link. Check your network and Local Network access. \(error.localizedDescription)")
            case .cancelled: self.end("Sharing stopped.")
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, self.live(), self.clients.count < 6,
                  case .hostPort(.ipv4(let remote), _) = connection.endpoint,
                  ip.isLoopback ? remote.isLoopback : PhoneNetwork.isPrivate(remote) else {
                connection.cancel()
                return
            }
            let client = PhoneClient(connection, peer: remote.rawValue.map(String.init).joined(separator: "."))
            self.clients[ObjectIdentifier(client)] = client
            connection.stateUpdateHandler = { [weak self, weak client] state in
                guard let self, let client else { return }
                switch state {
                case .ready:
                    guard case .hostPort(.ipv4(let local), _) = client.connection.currentPath?.localEndpoint,
                          local.rawValue == ip.rawValue else { self.close(client); return }
                    self.readHeaders(client)
                case .failed, .cancelled: self.close(client)
                default: break
                }
            }
            connection.start(queue: self.queue)
        }
        listener.start(queue: queue)
    }

    private func live() -> Bool {
        guard !ended else { return false }
        guard Date() < expiry, DispatchTime.now() < deadline else { end("Link expired."); return false }
        return true
    }

    // A new request may arrive between a deadline and the next cleanup tick.
    private func expireConsent() {
        let now = DispatchTime.now()
        if let waiting = pending, waiting.client.timeout <= now {
            pending = nil
            publish(.approval(nil))
            publish(.status("Transfer request expired."))
            reject(waiting.client, "408 Request Timeout")
        }
        if let grant, grant.expiry <= now {
            self.grant = nil
            publish(.status("Approval expired. Request a new transfer on the phone."))
        }
    }

    private func tick() {
        guard live() else { return }
        expireConsent()
        let now = DispatchTime.now()
        for client in clients.values where client.timeout <= now { close(client) }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.tick() }
    }

    private func end(_ reason: String) {
        guard !ended else { return }
        ended = true
        listener?.cancel()
        listener = nil
        for client in clients.values { client.connection.cancel() }
        clients.removeAll()
        pending = nil
        grant = nil
        transfer = nil
        sources.removeAll()
        page.removeAll()
        publish(.ended(reason))
    }

    private func close(_ client: PhoneClient, sent: Bool = false) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        client.connection.cancel()
        if pending?.client === client {
            pending = nil
            publish(.approval(nil))
            publish(.status("Transfer request expired."))
        }
        if transfer === client {
            transfer = nil
            let message = (sent || client.saved ? client.result : nil) ?? "Transfer interrupted."
            if mode.singleUse { end(message) } else { publish(.status(message)) }
        }
    }

    private func readHeaders(_ client: PhoneClient) {
        let limit = 16_384
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: limit - client.buffer.count) {
            [weak self, weak client] data, _, complete, error in
            guard let self, let client, self.live() else { return }
            guard error == nil, let data, !data.isEmpty else { self.close(client); return }
            client.buffer.append(data)
            if let end = client.buffer.range(of: Data("\r\n\r\n".utf8)) {
                guard let request = PhoneRequest(client.buffer.prefix(upTo: end.lowerBound)) else {
                    self.reject(client, "400 Bad Request"); return
                }
                client.buffer = Data(client.buffer.suffix(from: end.upperBound))
                self.route(client, request)
            } else if client.buffer.count >= limit || complete {
                self.reject(client, "400 Bad Request")
            } else {
                self.readHeaders(client)
            }
        }
    }

    private func route(_ client: PhoneClient, _ request: PhoneRequest) {
        guard !host.isEmpty, request.headers["host"] == host, request.path.hasPrefix(prefix),
              request.headers["origin"].map({ $0 == "http://" + host }) ?? true else {
            reject(client, "404 Not Found"); return
        }
        guard !mode.singleUse || transfer == nil else { reject(client, "410 Gone"); return }
        expireConsent()
        let route = String(request.path.dropFirst(prefix.count))
        if route == "upload", request.method == "POST", let grant,
           grant.expiry > .now(), grant.offer.peer == client.peer,
           request.headers["x-quant-approval"] == grant.token,
           request.length == grant.offer.size, client.buffer.count <= request.length {
            self.grant = nil
            transfer = client
            publish(.status("Receiving \(grant.offer.name)…"))
            receive(client, offer: grant.offer)
            return
        }
        guard request.length == 0, client.buffer.isEmpty else { reject(client, "400 Bad Request"); return }
        if route.isEmpty, request.method == "GET" {
            reply(client, body: page, type: "text/html; charset=utf-8")
        } else if request.method == "POST", route == "offer", let limit = mode.incomingLimit {
            offer(client, request, limit: limit)
        } else if request.method == "POST", let index = sources.indices.first(where: { route == "download/\($0)" }) {
            download(client, source: sources[index])
        } else {
            reject(client, "404 Not Found")
        }
    }

    private func offer(_ client: PhoneClient, _ request: PhoneRequest, limit: Int) {
        guard pending == nil, grant == nil, transfer == nil else { reject(client, "409 Conflict"); return }
        let fields = request.headers
        let minimum = mode.receivesText ? 1 : 0
        guard let count = fields["x-quant-size"], count.allSatisfy(\.isNumber),
              let size = Int(count), (minimum...limit).contains(size) else {
            reject(client, "413 Payload Too Large"); return
        }
        guard let code = fields["x-quant-code"], code.count == 6, code.allSatisfy(\.isNumber),
              let encoded = fields["x-quant-name"], encoded.utf8.count <= 1024,
              let name = encoded.removingPercentEncoding else { reject(client, "400 Bad Request"); return }
        let offer = PhoneOffer(peer: client.peer, code: code,
                               name: mode.receivesText ? "Text" : PhoneSource.cleanName(name), size: size)
        pending = (offer, client)
        client.timeout = .now() + timeouts.consent
        publish(.status("Approve only if the codes match."))
        publish(.approval(offer))
        // The offer has no body. A browser that closes the page while approval
        // is pending must release the slot without waiting out the consent timer.
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) {
            [weak self, weak client] _, _, _, _ in
            guard let self, let client, self.pending?.client === client else { return }
            self.pending = nil
            self.publish(.approval(nil))
            self.publish(.status("The sender disconnected. Ready for another request."))
            self.close(client)
        }
    }

    private func receive(_ client: PhoneClient, offer: PhoneOffer) {
        guard live() else { return }
        progress(client, bytes: client.buffer.count, total: offer.size)
        let left = offer.size - client.buffer.count
        if left > 0 {
            client.timeout = .now() + timeouts.inactivity
            client.connection.receive(minimumIncompleteLength: 1, maximumLength: min(left, 131_072)) {
                [weak self, weak client] data, _, _, error in
                guard let self, let client else { return }
                guard error == nil, let data, !data.isEmpty else { self.close(client); return }
                client.buffer.append(data)
                self.receive(client, offer: offer)
            }
            return
        }
        do {
            switch mode {
            case .receiveFile:
                let url = try PhoneSource.save(client.buffer, name: offer.name)
                publish(.receivedFile(url))
                client.result = "File saved in the QUANT output folder."
            case .receiveText:
                guard let message = String(validating: client.buffer, as: UTF8.self) else {
                    client.result = "The received text is not UTF-8."
                    reject(client, "400 Bad Request"); return
                }
                publish(.receivedText(message))
                client.result = "Text received. Review it before copying."
            default: close(client); return
            }
            client.saved = true
            reply(client, body: Data("Received".utf8))
        } catch {
            client.result = "Could not save this file. \(error.localizedDescription)"
            reject(client, "500 Internal Server Error")
        }
    }

    private func download(_ client: PhoneClient, source: PhoneSource) {
        guard transfer == nil else { reject(client, "409 Conflict"); return }
        guard source.unchanged(), (try? source.file.seek(toOffset: 0)) != nil else {
            reject(client, "410 Gone")
            publish(.status("File changed. Stop and choose the file again."))
            return
        }
        transfer = client
        publish(.status("Sending \(source.name)…"))
        let head = headers("200 OK", type: "application/octet-stream", size: source.size, disposition: source.disposition)
        if source.size == 0 {
            client.result = "Sent \(source.name)."
            send(client, data: head)
        } else {
            send(client, data: head) { [weak self] client in self?.stream(client, source, offset: 0) }
        }
    }

    private func stream(_ client: PhoneClient, _ source: PhoneSource, offset: Int) {
        guard live() else { return }
        let count = min(source.size - offset, 131_072)
        guard source.unchanged(), let chunk = try? source.file.read(upToCount: count),
              !chunk.isEmpty, source.unchanged() else { close(client); return }
        let next = offset + chunk.count
        progress(client, bytes: next, total: source.size)
        if next == source.size {
            client.result = "Sent \(source.name)."
            send(client, data: chunk)
        } else {
            send(client, data: chunk) { [weak self] client in self?.stream(client, source, offset: next) }
        }
    }

    private func progress(_ client: PhoneClient, bytes: Int, total: Int) {
        let percent = total == 0 ? 100 : 100 * bytes / total
        guard client.percent != percent else { return }
        client.percent = percent
        publish(.progress(Double(percent) / 100))
    }

    private func headers(_ status: String, type: String, size: Int, disposition: String? = nil) -> Data {
        var fields = [
            "HTTP/1.1 \(status)", "Connection: close", "Content-Type: \(type)", "Content-Length: \(size)",
            "Cache-Control: no-store", "X-Content-Type-Options: nosniff", "Referrer-Policy: same-origin",
            "Content-Security-Policy: default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; form-action 'self'; base-uri 'none'"
        ]
        if let disposition { fields.append("Content-Disposition: " + disposition) }
        return Data((fields.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    private func reject(_ client: PhoneClient, _ status: String) {
        reply(client, status: status, body: Data(status.utf8))
    }

    private func reply(_ client: PhoneClient, status: String = "200 OK", body: Data,
                       type: String = "text/plain; charset=utf-8") {
        var data = headers(status, type: type, size: body.count)
        data.append(body)
        send(client, data: data)
    }

    private func send(_ client: PhoneClient, data: Data, next: ((PhoneClient) -> Void)? = nil) {
        client.timeout = .now() + timeouts.inactivity
        client.connection.send(content: data, contentContext: next == nil ? .finalMessage : .defaultMessage,
                               isComplete: true, completion: .contentProcessed { [weak self, weak client] error in
            guard let self, let client, self.live() else { return }
            if error == nil, let next { next(client) }
            else { self.close(client, sent: error == nil) }
        })
    }
}
