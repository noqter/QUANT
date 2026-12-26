import AppKit
import ScreenCaptureKit
import SwiftUI

private struct BridgeDisplay: Identifiable {
    let id: CGDirectDisplayID
    let name: String

    @MainActor static var available: [Self] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let size = screen.frame.size
            return Self(id: number.uint32Value, name: "\(screen.localizedName) · \(Int(size.width)) × \(Int(size.height))")
        }
    }
}

/// Freeze only the selections relevant to this connection at pairing time.
struct BridgeSelection {
    let mode: String
    let ip: String
    let display: CGDirectDisplayID
    let route: AudioDeviceID
    let typing: Bool

    var canStart: Bool { !ip.isEmpty && (mode != "second" || display != 0) }
}

@MainActor
final class BridgeSession: ObservableObject {
    enum Phase { case idle, preparing, scanning, confirming, authorizing, connected }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message = ""
    let camera = BridgeCameraFeed()
    var preview: CGImage? { camera.preview }
    @Published private(set) var sharing = false
    @Published var pointerReady = false
    @Published private(set) var recordingReady = false
    private let recordingAccess: () -> Bool
    @Published private(set) var audioSettingsNeeded = false
    private let pointerAccess: () -> Bool
    private let pointerInput: ((BridgeInput, Bool) -> Void)?
    private(set) var lastGesture: ContinuousClock.Instant?
    private(set) var speaker = BridgeSpeakerHealth()
    private(set) var lastTestTone: ContinuousClock.Instant?
    var macSignal: BridgeCapture.SpeakerStatus { capture?.speakerStatus ?? .waiting }
    var receivedAt: Date { link?.receivedAt ?? .distantPast }
    @Published var volume = 0.5 {
        didSet { player?.volume(Float(volume)) }
    }
    private(set) var address = "", obs = "", fingerprint = "", code = "", peer = ""
    private(set) var qr: CGImage?
    private(set) var selection: BridgeSelection?
    private var generation = UUID()
    private var link: BridgeLink?
    private var player: BridgePlayer?
    private var touch: BridgeTouch?
    private var capture: BridgeCapture?
    private var stream: SCStream?
    private var work: Task<Void, Never>?

    init(pointerAccess: @escaping () -> Bool = { QInputAccess.pointer.granted },
         pointerInput: ((BridgeInput, Bool) -> Void)? = nil,
         recordingAccess: @escaping () -> Bool = { CGPreflightScreenCaptureAccess() }) {
        self.recordingAccess = recordingAccess
        self.pointerAccess = pointerAccess
        self.pointerInput = pointerInput
    }

    @discardableResult
    func checkPointerAccess() -> Bool {
        let granted = pointerAccess()
        if pointerReady != granted { pointerReady = granted }
        if !granted, selection?.mode == "touchpad", phase == .authorizing || phase == .connected {
            stop("Remote control stopped because macOS no longer allows pointer events. Check access before approving a new session.")
        }
        return granted
    }

    // Both streams use SCShareableContent before starting ScreenCaptureKit.
    // Probing here never starts a stream and never asks for permission.
    @discardableResult
    func checkRecordingAccess() -> Bool {
        let granted = recordingAccess()
        if recordingReady != granted { recordingReady = granted }
        return granted
    }

    private func readyToShare(_ mode: String) -> Bool {
        switch mode {
        case "touchpad": checkPointerAccess()
        case "speaker", "second": checkRecordingAccess()
        default: true
        }
    }

    // A view can be released without a final onDisappear callback.
    deinit {
        link?.stop()
        work?.cancel()
        stream?.stopCapture(completionHandler: { _ in })
        player?.stop()
    }

    func start(_ selection: BridgeSelection) {
        guard phase == .idle, selection.canStart else { return }
        // A QR ticket is an invitation to compare codes. It cannot grant control.
        _ = readyToShare(selection.mode)
        audioSettingsNeeded = false
        self.selection = selection
        message = ""
        phase = .preparing
        let token = generation
        let link = BridgeLink { [weak self] event in
            guard let self, self.generation == token else { return }
            self.receive(event)
        }
        self.link = link
        link.start(mode: selection.mode, ip: selection.ip, typing: selection.typing)
    }

    func approve() {
        guard phase == .confirming, !code.isEmpty, let link, let selection else { return }
        guard readyToShare(selection.mode) else { return }
        message = ""
        phase = .authorizing
        link.send("allow", value: code)
        code = ""
    }

    func sendSpeakerTest() {
        guard phase == .connected, selection?.mode == "speaker", sharing, speaker.canTest,
              lastTestTone.map({ ContinuousClock.now - $0 >= .seconds(2) }) ?? true else { return }
        lastTestTone = .now
        capture?.sendTestTone()
    }

    private func receive(_ event: BridgeEvent) {
        guard let link, let selection else { return }
        let mode = selection.mode
        switch event {
        case .ticket(let url, let obs, let fingerprint, let qr) where phase == .preparing:
            address = url
            self.obs = obs
            self.fingerprint = fingerprint
            self.qr = qr
            phase = .scanning
        case .pair(let code, let peer) where phase == .scanning:
            self.code = code
            self.peer = peer
            address = ""
            qr = nil
            phase = .confirming
        case .ready where phase == .authorizing:
            guard readyToShare(mode) else {
                if phase != .idle { stop("Recording permission changed. Check access and pair again.") }
                return
            }
            phase = .connected
            fingerprint = ""
            let token = generation
            let failure: @MainActor (String) -> Void = { [weak self] message in
                guard let self, self.generation == token else { return }
                self.stop(message)
            }
            switch mode {
            case "touchpad":
                if pointerInput == nil { touch = BridgeTouch() }
            case "wifimic":
                let playback = BridgePlayer(route: selection.route, volume: Float(volume), failure: failure)
                player = playback
                link.routeMicrophone { [weak playback] in playback?.play($0) }
            case "second", "speaker":
                let capture = BridgeCapture(sound: mode == "speaker", link: link, failure: failure)
                self.capture = capture
                work = Task { [weak self, display = selection.display] in
                    do {
                        try Task.checkCancellation()
                        let stream = try await capture.makeStream(displayID: display)
                        try Task.checkCancellation()
                        try await stream.startCapture()
                        guard let self, self.generation == token, !Task.isCancelled else {
                            try? await stream.stopCapture()
                            return
                        }
                        self.stream = stream
                        self.sharing = true
                    } catch {
                        if let self, self.generation == token, mode == "speaker" {
                            self.audioSettingsNeeded = true
                        }
                        failure("Sharing stopped. Check Screen & System Audio Recording in System Settings. " + error.localizedDescription)
                    }
                }
            default: break
            }
        case .mirror(let generation) where phase == .connected && mode == "second":
            capture?.setMirrorVideo(generation)
        case .jpegReason(let reason) where phase == .connected && mode == "wificam":
            camera.jpegReason = reason
        case .image(let image, let fps) where phase == .connected && mode == "wificam":
            camera.ingest(image, fps: fps, codec: "JPEG")
        case .video(let image, let fps) where phase == .connected && mode == "wificam":
            camera.ingest(image, fps: fps, codec: "H.264")
        case .clear:
            camera.clear()
        case .speaker(let report) where phase == .connected && mode == "speaker":
            speaker.receive(report)
        case .input(let request) where phase == .connected && mode == "touchpad":
            guard checkPointerAccess() else { return }
            lastGesture = .now
            if let pointerInput { pointerInput(request, selection.typing) }
            else { touch?.apply(request, typing: selection.typing) }
        case .failure(let message): stop(message)
        case .closed:
            stop(phase == .preparing ? "Could not start the phone connection. Check Node.js and local network access."
                 : "The phone disconnected or the session expired.")
        default: break
        }
    }

    func stop(_ message: String = "") {
        generation = UUID()
        link?.stop()
        link = nil
        selection = nil
        work?.cancel()
        work = nil
        stream?.stopCapture(completionHandler: { _ in })
        stream = nil
        capture = nil
        player?.stop()
        player = nil
        touch = nil
        lastGesture = nil
        speaker = BridgeSpeakerHealth()
        lastTestTone = nil
        camera.clear()
        qr = nil
        address = ""
        obs = ""
        fingerprint = ""
        code = ""
        peer = ""
        sharing = false
        self.message = message
        phase = .idle
    }
}

struct BridgePanel: View {
    let id: String
    @StateObject private var session = BridgeSession()
    @State private var networks = [BridgeLAN]()
    @State private var ip = ""
    @State private var displays = [BridgeDisplay]()
    @State private var display: CGDirectDisplayID = 0
    @State private var routes = [BridgeRoute.system]
    @State private var route: AudioDeviceID = 0
    @State private var typing = false
    @State private var copied = false
    @State private var askedForAccess = false

    private var usesCapture: Bool { id == "speaker" || id == "second" }
    private var needsAccess: Bool {
        id == "touchpad" ? !session.pointerReady : usesCapture && !session.recordingReady
    }

    private func recheckAccess() {
        if id == "touchpad" { session.checkPointerAccess() }
        if usesCapture { session.checkRecordingAccess() }
        if !needsAccess { askedForAccess = false }
    }

    // A request made on the pairing screen must never double as consent to
    // connect a phone, including when macOS grants access synchronously.
    private func requestAccess() {
        recheckAccess()
        guard needsAccess else { return }
        askedForAccess = true
        if id == "touchpad" { QInputAccess.pointer.request() }
        if usesCapture { _ = CGRequestScreenCaptureAccess() }
        recheckAccess()
    }

    private var displayName: String { displays.first { $0.id == display }?.name ?? "Selected display" }
    private var outputName: String { routes.first { $0.id == route }?.name ?? "System output" }

    func selection(ip: String, display: CGDirectDisplayID, route: AudioDeviceID, typing: Bool) -> BridgeSelection {
        BridgeSelection(mode: id, ip: ip, display: id == "second" ? display : 0,
                        route: id == "wifimic" ? route : 0, typing: id == "touchpad" && typing)
    }

    private var scope: String {
        switch id {
        case "wificam": return "Preview your phone camera here or add its local Browser source to OBS. Start Virtual Camera in OBS to use it in other apps."
        case "wifimic": return "Play your phone microphone through a Mac audio output. Use headphones to prevent feedback."
        case "touchpad": return typing
            ? "Your approved phone can move the pointer, click, scroll, control media and type in the active app."
            : "Your approved phone can move the pointer, click, scroll and control media. Typing is off."
        case "second": return "Mirror the selected display on your phone. The entire display is visible, including notifications. Sound stays on your Mac."
        default: return "Stream other apps’ audio, including notifications, to your phone. Your Mac keeps playing sound. The microphone stays off."
        }
    }

    private var approval: String {
        switch id {
        case "second": return "Allow display sharing"
        case "speaker": return "Allow audio sharing"
        case "touchpad": return typing ? "Allow pointer and keyboard" : "Allow pointer and media controls"
        case "wifimic": return "Allow microphone playback"
        default: return "Allow camera connection"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !session.message.isEmpty {
                Label(session.message, systemImage: "info.circle").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if session.audioSettingsNeeded && !needsAccess {
                    BridgeSpeakerPanel.settings
                }
            }
            if session.phase == .idle {
                setup
            } else {
                HStack(spacing: 10) {
                    if session.phase == .connected {
                        Label("Phone connected · \(session.peer)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green).font(.headline)
                    } else {
                        Label("Pairing", systemImage: "iphone").font(.headline)
                    }
                    Spacer()
                    Button("Stop", role: .destructive) { session.stop() }.keyboardShortcut(.cancelAction)
                }
                switch session.phase {
                case .scanning: scanning
                case .confirming: confirmation
                case .connected: live
                default: ProgressView("Preparing secure connection…").controlSize(.small)
                }
            }
            if needsAccess && session.phase != .connected {
                if id == "touchpad" {
                    QAccessibilitySetup(granted: $session.pointerReady, access: .pointer,
                                        showRequest: session.phase != .confirming)
                } else {
                    recordingSetup
                }
                if askedForAccess {
                    Text("If macOS asks for a restart, reopen this copy and pair again.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Text(session.phase == .connected
                 ? "Leaving this tool ends the session. Maximum duration is 2 hours."
                 : "Pairing expires after 3 minutes.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            refresh()
            recheckAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            recheckAccess()
        }
        .task(id: session.phase) {
            guard id == "touchpad" || usesCapture else { return }
            guard session.phase != .idle else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if id == "touchpad" || session.phase == .confirming { recheckAccess() }
                else { return }
            }
        }
        .onDisappear { session.stop() }
        .onChange(of: session.phase) { _, phase in
            copied = false
            if phase == .idle { typing = false }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in session.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in session.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in session.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in session.stop() }
    }

    private func refresh() {
        networks = BridgeLAN.list()
        if !networks.contains(where: { $0.id == ip }) { ip = networks.first?.id ?? "" }
        if id == "second" {
            displays = BridgeDisplay.available
            if !displays.contains(where: { $0.id == display }) { display = displays.first?.id ?? 0 }
        }
        if id == "wifimic" {
            routes = BridgeRoute.outputs()
            if !routes.contains(where: { $0.id == route }) { route = 0 }
        }
    }

    private var recordingSetup: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                Label("Screen & System Audio Recording required", systemImage: "lock.fill").font(.headline)
                Text(id == "speaker"
                     ? "The Mac uses ScreenCaptureKit here. Choose the top section in recording settings. Only audio is sent to your phone."
                     : "Allow this copy of QUANT in recording settings before sharing your display.")
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if session.phase != .confirming {
                        Button("Request recording access…", action: requestAccess)
                    }
                    Button("Check again", action: recheckAccess)
                    BridgeSpeakerPanel.settings
                }
                QRunningCopy()
            }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var setup: some View {
        let options = selection(ip: ip, display: display, route: route, typing: typing)
        return VStack(alignment: .leading, spacing: 16) {
            Text(scope).fixedSize(horizontal: false, vertical: true)
            if id == "touchpad" && session.pointerReady {
                HStack {
                    Label("Pointer access available", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    BridgePointerTest()
                }
            } else if usesCapture && session.recordingReady {
                Label("Recording access available", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        if networks.isEmpty {
                            Text("No private IPv4 address found. Connect to Wi-Fi or Ethernet.").foregroundStyle(.secondary)
                            Spacer()
                        } else {
                            Picker("Local network", selection: $ip) {
                                ForEach(networks) { network in
                                    Text("\(network.name) · \(network.id)").tag(network.id)
                                }
                            }
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { refresh() }
                    }
                    if id == "second" {
                        Picker("Display", selection: $display) {
                            ForEach(displays) { screen in Text(screen.name).tag(screen.id) }
                        }
                    } else if id == "wifimic" {
                        Picker("Audio output", selection: $route) {
                            ForEach(routes) { output in Text(output.name).tag(output.id) }
                        }
                        Text("For use in calls, choose an installed loopback device here and select its input in your calling app. QUANT doesn’t install a driver.")
                            .foregroundStyle(.secondary).font(.callout)
                    } else if id == "touchpad" {
                        Toggle("Allow typing and editing keys for this session", isOn: $typing)
                    }
                    Button("Create pairing QR code", systemImage: "qrcode") {
                        session.start(options)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!options.canStart)
                    if needsAccess {
                        Label("You can scan now. Set up Mac access below before approving your phone.", systemImage: "lock")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("Pair one phone", systemImage: "lock.shield").font(.headline)
                Text("Use the same trusted Wi-Fi network. Scan the code with your phone and compare the six digits before approving.")
                if id == "wificam" || id == "wifimic" {
                    Text("Some browsers block camera or microphone access with a temporary self-signed certificate.")
                } else if id == "speaker" {
                    Text("After approval, play audio in another Mac app and tap Play on your phone.")
                }
            }
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scanning: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 20) {
                    if let image = session.qr {
                        Image(image, scale: 2, label: Text("Pairing QR code"))
                            .interpolation(.none).frame(width: 216, height: 216)
                            .background(.white, in: RoundedRectangle(cornerRadius: 10))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Scan with your phone camera").font(.headline)
                        Text("Use the same trusted network. Verify the temporary HTTPS certificate on the phone before continuing.")
                            .foregroundStyle(.secondary)
                        Text(session.address.split(separator: "/").dropFirst().first.map(String.init) ?? ip)
                            .monospacedDigit().textSelection(.enabled)
                        Button(copied ? "Copied" : "Copy pairing URL", systemImage: "doc.on.doc") {
                            Q.copy(session.address)
                            copied = true
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                fingerprint
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var fingerprint: some View {
        DisclosureGroup("SHA-256 certificate fingerprint") {
            Text(verbatim: session.fingerprint).font(.system(.caption, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(.top, 5)
        }
    }

    private var confirmation: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Text("Compare the six digits on your phone").font(.headline)
                HStack(spacing: 16) {
                    Text(verbatim: session.code).font(.system(size: 30, weight: .semibold, design: .monospaced)).kerning(4)
                    Text(session.peer).monospacedDigit().foregroundStyle(.secondary)
                }
                Text(scope).fixedSize(horizontal: false, vertical: true)
                if id == "second" { LabeledContent("Display", value: displayName) }
                if id == "wifimic" { LabeledContent("Audio output", value: outputName) }
                Text("Approve only your own phone and only if both codes match.").foregroundStyle(.secondary)
                if needsAccess {
                    Label("Your phone will wait. After setup, compare the code again and approve here.", systemImage: "lock")
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if needsAccess {
                        Button(id == "touchpad" ? "Set up pointer access…" : "Set up recording access…",
                               action: requestAccess).buttonStyle(.borderedProminent)
                    } else {
                        Button(approval) { session.approve() }.buttonStyle(.borderedProminent)
                    }
                    Button("Decline") { session.stop() }
                }
                fingerprint
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var live: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                switch id {
                case "wificam":
                    BridgeCameraPanel(feed: session.camera)
                    HStack {
                        Button(copied ? "OBS URL copied" : "Copy OBS URL", systemImage: "doc.on.doc") {
                            Q.copy(session.obs)
                            copied = true
                        }
                    }
                    Text(scope).foregroundStyle(.secondary)
                case "wifimic":
                    TimelineView(.periodic(from: .now, by: 0.5)) { timeline in
                        Text(timeline.date.timeIntervalSince(session.receivedAt) < 0.8
                             ? "Receiving phone audio" : "Tap Start on your phone and allow microphone access.")
                    }
                    LabeledContent("Audio output", value: outputName)
                    Slider(value: $session.volume, in: 0...1) { Text("Playback level") }
                case "touchpad":
                    TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                        if let block = BridgeTouch.currentBlock {
                            Label(block.reason, systemImage: "pause.circle").foregroundStyle(.orange)
                        } else if let last = session.lastGesture, ContinuousClock.now - last < .seconds(2) {
                            Label("Receiving input", systemImage: "hand.draw.fill").foregroundStyle(.green)
                        } else {
                            Label("Ready for gestures", systemImage: "hand.draw")
                        }
                    }
                    Text("Swipe on your phone to move the pointer. Tap to click or hold for a right-click.")
                    Text(scope).foregroundStyle(.secondary)
                case "speaker":
                    BridgeSpeakerPanel(session: session)
                default:
                    if session.sharing {
                        Label("Mirroring \(displayName)", systemImage: "display")
                        Text("Tap Full screen on the phone for a larger view.").foregroundStyle(.secondary)
                    } else {
                        ProgressView("Waiting for macOS sharing permission…").controlSize(.small)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Deliberate, local check before pairing. Never click, type or move a
/// pointer back if the user has already moved it somewhere else.
private struct BridgePointerTest: View {
    @State private var running = false
    @State private var result = ""

    var body: some View {
        Button("Test pointer") { running = true }
            .help("Move the pointer 12 points and back without clicking.")
            .disabled(running)
            .task(id: running) {
                guard running else { return }
                defer { running = false }
                result = await BridgeTouch.testMotion()
            }
        if !result.isEmpty { Text(result).font(.callout).fixedSize(horizontal: false, vertical: true) }
    }
}
