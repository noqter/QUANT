import AppKit
import Combine
import CoreServices
import SwiftUI

struct PrivacyPanel: View {
    let id: String

    var body: some View {
        switch id {
        case "limiter": LimitedDownloadView()
        case "antiscreenshare": DisplayCoverView()
        default: EmptyView()
        }
    }
}

// MARK: - One explicitly initiated transfer

enum QLimitedDownload {
    // The delegate may finish quitting before the cancelled task gets its next
    // turn. Register files synchronously and serialize cleanup with creation.
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var active = Set<URL>()
        private var terminating = false

        func prepare(_ data: Data, in parent: URL) throws -> URL {
            try lock.withLock {
                guard !terminating else { throw CancellationError() }
                let fm = FileManager.default
                let folder = parent.appendingPathComponent("QUANT-" + UUID().uuidString, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
                let config = folder.appendingPathComponent("request")
                active.insert(config)
                guard fm.createFile(atPath: config.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    removeLocked(config)
                    throw QError("Could not prepare the download.")
                }
                return config
            }
        }

        func withLink(_ config: URL, transfer: () async throws -> String) async throws -> String {
            try await withTaskCancellationHandler {
                defer { clearLink(config) }
                try Task.checkCancellation()
                return try await transfer()
            } onCancel: {
                self.clearLink(config)
            }
        }

        func clearLink(_ config: URL) {
            lock.withLock {
                if active.contains(config) { try? FileManager.default.removeItem(at: config) }
            }
        }

        func finish(_ config: URL) { lock.withLock { removeLocked(config) } }

        func terminate() {
            lock.withLock {
                terminating = true
                for config in active { removeLocked(config) }
            }
        }

        private func removeLocked(_ config: URL) {
            guard active.contains(config) else { return }
            let fm = FileManager.default
            try? fm.removeItem(at: config)
            // Keep a failed cleanup registered for another attempt on quit.
            if (try? fm.removeItem(at: config.deletingLastPathComponent())) != nil {
                active.remove(config)
            }
        }
    }

    static let requests = Requests()
    static func cleanupForTermination() { requests.terminate() }

    enum Unit: String, CaseIterable {
        case bits = "Mbps", bytes = "MB/s"
        var multiplier: Double { self == .bits ? 125_000 : 1_000_000 }
        var range: String { self == .bits ? "0.1 to 10000 Mbps" : "0.0125 to 1250 MB/s" }
    }

    struct Sample {
        let bytes: Int64
        let elapsed: TimeInterval
        let unit: Unit

        var average: Double { elapsed > 0 ? Double(bytes) / elapsed / unit.multiplier : 0 }

        var detail: String {
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            guard bytes > 0, elapsed > 0 else { return size }
            let rate = average.formatted(.number.precision(.significantDigits(1...4)))
            return "\(size) received · \(rate) \(unit.rawValue) average"
        }
    }

    static func rate(_ text: String, unit: Unit) -> Int? {
        let number = text.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard number.utf8.count <= 24, number.allSatisfy({ "0123456789.".contains($0) }),
              let value = Double(number), (12_500...1_250_000_000).contains(value * unit.multiplier)
        else { return nil }
        return Int((value * unit.multiplier).rounded())
    }

    static func address(_ text: String) -> URL? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._:[]"))
        guard raw.utf8.count <= 16_384,
              var parts = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.encodedHost, !host.isEmpty, !host.hasPrefix("."), !host.contains(".."),
              host.rangeOfCharacter(from: hostCharacters.inverted) == nil,
              parts.user == nil, parts.password == nil,
              parts.rangeOfPort == nil || (1...65535).contains(parts.port ?? 0)
        else { return nil }
        parts.fragment = nil
        // The URL is the only value inserted into a quoted curl configuration line.
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "\"\\"))
        guard let url = parts.url, url.absoluteString.rangeOfCharacter(from: forbidden) == nil
        else { return nil }
        return url
    }

    static func configuration(for url: URL) throws -> Data {
        guard let valid = address(url.absoluteString) else { throw QError("Check the direct file link.") }
        return Data("url = \"\(valid.absoluteString)\"\n".utf8)
    }

    static func filename(_ url: URL) -> (stem: String, ext: String) {
        let name = url.hasDirectoryPath ? "" : url.deletingPathExtension().lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_. "))
        let stem = name.components(separatedBy: allowed.inverted).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        let ext = url.hasDirectoryPath ? "" : url.pathExtension
        let safe = (1...16).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return (stem.isEmpty ? "Download" : stem, safe ? ext : "bin")
    }

    static func arguments(_ url: URL, rate: Int, config: URL, partial: URL) -> [String] {
        let redirects = url.scheme?.lowercased() == "https" ? "=https" : "=http,https"
        return [
            "--disable", "--globoff", "--silent", "--show-error", "--fail",
            "--proto", "=http,https", "--proto-redir", redirects, "--disallow-username-in-url",
            "--location", "--max-redirs", "5", "--connect-timeout", "20",
            "--speed-limit", "1", "--speed-time", "45", "--limit-rate", String(rate),
            "--output", partial.path, "--write-out", "%{http_code}", "--config", config.path
        ]
    }

    static func fetch(_ url: URL, rate: Int, temporaryDirectory: URL = FileManager.default.temporaryDirectory,
                      progress: @escaping @MainActor @Sendable (Int64) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let data = try configuration(for: url)
        let name = filename(url)
        let output = try Q.uniqueOutput(name.stem, ext: name.ext)
        let fm = FileManager.default
        // Keep signed links out of process arguments, recent items and the output folder.
        let config = try requests.prepare(data, in: temporaryDirectory)
        defer { requests.finish(config) }
        var partial = config.deletingLastPathComponent().appendingPathComponent("download.part")
        let watchedFile = partial.path
        let monitor = Task {
            var linkNeeded = true
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                if let size = try? fm.attributesOfItem(atPath: watchedFile)[.size] as? NSNumber {
                    // curl has already parsed the request once it creates the output.
                    if linkNeeded { requests.clearLink(config); linkNeeded = false }
                    await MainActor.run {
                        if !Task.isCancelled { progress(size.int64Value) }
                    }
                }
            }
        }
        defer { monitor.cancel() }
        let args = arguments(url, rate: rate, config: config, partial: partial)
        let status = try await requests.withLink(config) {
            try await Q.run("/usr/bin/curl", args)
        }
        monitor.cancel()
        try Task.checkCancellation()
        guard let code = Int(status) else {
            throw QError("The server did not return a file. Check the direct link.")
        }
        // A successful HTTP exchange can still mean queued work, no content or
        // a byte range. This direct GET never requests a range or resumes a file.
        guard code == 200 || code == 203 else {
            throw QError("HTTP \(code) did not return a complete file. Check the direct link.")
        }

        // Preserve macOS download handling. Never launch received content automatically.
        var metadata = URLResourceValues()
        metadata.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        try partial.setResourceValues(metadata)
        let finalSize = try fm.attributesOfItem(atPath: partial.path)[.size] as? NSNumber
        try Task.checkCancellation()
        try fm.moveItem(at: partial, to: output)
        // A short transfer may complete before the first timer tick.
        if let finalSize { await progress(finalSize.int64Value) }
        return output
    }
}

private struct LimitedDownloadView: View {
    @State private var address = ""
    @State private var speed = "25"
    @State private var unit = QLimitedDownload.Unit.bits
    @State private var sample: QLimitedDownload.Sample?
    @State private var job: Task<Void, Never>?
    @State private var result: URL?
    @State private var message = ""

    var body: some View {
        let link = QLimitedDownload.address(address)
        let rate = QLimitedDownload.rate(speed, unit: unit)
        VStack(alignment: .leading, spacing: 16) {
            Text("Set an average speed limit for one file you download here. Short bursts can exceed the limit. Other apps and existing downloads are unaffected.")
                .foregroundStyle(.secondary)
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Direct file link").font(.headline)
                    TextField("https://example.com/archive.zip", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Direct file link")
                        .autocorrectionDisabled()
                        .onChange(of: address) {
                            if job == nil { result = nil; sample = nil; message = "" }
                        }
                    if !address.isEmpty && link == nil {
                        Text("Use an HTTP or HTTPS link without a username or password.").foregroundStyle(.orange)
                    } else if link?.scheme?.lowercased() == "http" {
                        Label("This HTTP link is unencrypted.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Divider()
                    HStack {
                        Text("Speed limit")
                        TextField("25", text: $speed)
                            .frame(width: 92).textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Speed limit")
                        Picker("Unit", selection: $unit) {
                            ForEach(QLimitedDownload.Unit.allCases, id: \.self) { Text($0.rawValue) }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 140)
                        .onChange(of: unit) { old, new in
                            if let value = QLimitedDownload.rate(speed, unit: old) {
                                speed = (Double(value) / new.multiplier)
                                    .formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
                            }
                        }
                        Spacer()
                        if let rate {
                            Text("\(rate.formatted()) B/s").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    if rate == nil { Text("Enter a speed from \(unit.range).").foregroundStyle(.orange) }
                    LabeledContent("Save to") {
                        Text(Q.outputDirectory.path).lineLimit(1).truncationMode(.middle).help(Q.outputDirectory.path)
                    }
                }
                .padding(8)
            }
            .disabled(job != nil)
            HStack(spacing: 12) {
                if let job {
                    Button("Cancel", role: .cancel) { job.cancel() }
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        if let link, let rate { start(link, rate: rate) }
                    } label: { Label("Download", systemImage: "arrow.down.circle") }
                    .buttonStyle(.borderedProminent)
                    .disabled(link == nil || rate == nil)
                }
                Text("Leaving this tool cancels an active download.").foregroundStyle(.secondary)
            }
            if job != nil || result != nil {
                Text(sample?.detail ?? "Waiting for data…").monospacedDigit()
            }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
            if let result {
                HStack {
                    Label(result.lastPathComponent, systemImage: "checkmark.circle.fill")
                        .lineLimit(1).truncationMode(.middle).help(result.path)
                    Spacer()
                    Button("Show in Finder") { Q.reveal(result) }
                }
            }
        }
        .onDisappear { job?.cancel() }
    }

    private func start(_ url: URL, rate: Int) {
        guard job == nil else { return }
        sample = nil
        result = nil
        message = ""
        let began = ProcessInfo.processInfo.systemUptime
        let selectedUnit = unit
        job = Task {
            defer { job = nil }
            do {
                result = try await QLimitedDownload.fetch(url, rate: rate) { count in
                    sample = .init(bytes: count, elapsed: ProcessInfo.processInfo.systemUptime - began, unit: selectedUnit)
                }
            } catch {
                message = Task.isCancelled ? "Download cancelled." : error.localizedDescription
            }
        }
    }
}

// MARK: - Local display cover

enum QCoverDuration: Int, CaseIterable {
    case fifteenSeconds = 15, thirtySeconds = 30, oneMinute = 60, fiveMinutes = 300
    var title: String { rawValue < 60 ? "\(rawValue) sec" : "\(rawValue / 60) min" }
    func interval(from start: Date) -> ClosedRange<Date> {
        start...start.addingTimeInterval(TimeInterval(rawValue))
    }
}

enum QCoverEvents {
    static func interruptions(app: NotificationCenter, workspace: NotificationCenter)
        -> Publishers.MergeMany<NotificationCenter.Publisher> {
        Publishers.MergeMany(
            app.publisher(for: NSApplication.willHideNotification),
            app.publisher(for: NSApplication.willTerminateNotification),
            workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
            workspace.publisher(for: NSWorkspace.screensDidSleepNotification),
            workspace.publisher(for: NSWorkspace.willSleepNotification)
        )
    }
}

// The controller can be exercised with a memory-only surface, without taking
// over a display or registering any global input handlers.
@MainActor protocol QCoverPanel: AnyObject {
    var stop: (() -> Void)? { get set }
    var occlusionState: NSWindow.OcclusionState { get }
    func setFrame(_ frame: NSRect, display: Bool)
    func makeKeyAndOrderFront(_ sender: Any?)
    func close()
}

private final class PrivacyWindow: NSWindow, QCoverPanel {
    var stop: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { stop?() }
    override func performClose(_ sender: Any?) { stop?() }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown && event.charactersIgnoringModifiers == "\u{1B}" { stop?() }
        else { super.sendEvent(event) }
    }
}

@MainActor final class QDisplayCover: ObservableObject {
    struct Display: Identifiable, Equatable {
        let id: UInt32
        let name: String
        let frame: CGRect
    }
    @Published private(set) var screens = [Display]()
    @Published var selection: UInt32 = 0
    @Published private(set) var interval: ClosedRange<Date>?
    @Published private(set) var message = ""
    private let displays: () -> [Display]
    private let makePanel: (Display, ClosedRange<Date>) -> QCoverPanel
    private var window: QCoverPanel?
    private var coveredID: UInt32?
    private var timeout: Task<Void, Never>?

    convenience init() {
        self.init(displays: Self.connectedDisplays, makePanel: Self.makeWindow)
    }

    init(displays: @escaping () -> [Display], makePanel: @escaping (Display, ClosedRange<Date>) -> QCoverPanel) {
        self.displays = displays
        self.makePanel = makePanel
    }

    private static func connectedDisplays() -> [Display] {
        NSScreen.screens.enumerated().compactMap { index, screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            return Display(id: number.uint32Value, name: "\(index + 1) · \(screen.localizedName)", frame: screen.frame)
        }
    }

    private static func makeWindow(_ display: Display, _ time: ClosedRange<Date>) -> QCoverPanel {
        let panel = PrivacyWindow(contentRect: display.frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.title = "QUANT display cover"
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.isMovable = false
        panel.canHide = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = NSHostingView(rootView: CoverContent(interval: time) { [weak panel] in panel?.stop?() })
        return panel
    }

    func refresh() {
        let requested = coveredID ?? selection
        let previous = screens.first(where: { $0.id == requested })
        let connected = displays()
        if screens != connected { screens = connected }
        if let display = connected.first(where: { $0.id == requested }) {
            if selection != requested { selection = requested }
            if previous?.frame != display.frame { window?.setFrame(display.frame, display: true) }
        } else {
            if window != nil { stop("The selected display disconnected. The cover has closed.") }
            let fallback = connected.first?.id ?? 0
            if selection != fallback { selection = fallback }
        }
    }

    func start(duration: QCoverDuration) {
        guard window == nil else { return }
        let requested = selection
        refresh()
        guard let display = screens.first(where: { $0.id == requested }) else {
            message = "The selected display is no longer available. Choose a display and try again."
            return
        }
        // The countdown starts before window setup. The timer must use the same
        // starting point even when the main actor is busy presenting the panel.
        let deadline = ContinuousClock.now.advanced(by: .seconds(duration.rawValue))
        let time = duration.interval(from: Date())
        let panel = makePanel(display, time)
        guard ContinuousClock.now < deadline else {
            panel.close()
            message = "The selected time elapsed before the cover could open."
            return
        }
        // A delayed callback from an earlier cover must not reveal a new one.
        panel.stop = { [weak self, weak panel] in
            guard let self, let panel, self.window === panel else { return }
            self.stop()
        }
        panel.setFrame(display.frame, display: true)
        window = panel
        coveredID = display.id
        interval = time
        message = ""
        // Keep the stop controls alive even if the parent view is torn down unexpectedly.
        timeout = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard self.window === panel else { return }
            self.stop("Time is up. The display is visible again.")
        }
        panel.makeKeyAndOrderFront(nil)
    }

    func interruptIfNeeded() {
        guard window != nil else { return }
        stop("The cover closed. Choose Cover display to start again.")
    }

    func visibilityChanged(_ changed: QCoverPanel?) {
        // A lock screen or another system surface can obscure the cover without
        // deactivating the session. Never keep reporting a hidden cover as active.
        guard let window, changed === window, !window.occlusionState.contains(.visible) else { return }
        interruptIfNeeded()
    }

    func stop(_ reason: String = "") {
        timeout?.cancel()
        timeout = nil
        let panel = window
        window = nil
        coveredID = nil
        interval = nil
        panel?.stop = nil
        panel?.close()
        message = reason
    }
}

private struct CoverContent: View {
    let interval: ClosedRange<Date>
    let stop: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Label("Display covered", systemImage: "eye.slash").font(.title2)
            Text(timerInterval: interval, showsHours: false)
                .font(.largeTitle.monospacedDigit()).multilineTextAlignment(.center)
            Button("Stop cover", action: stop)
                .keyboardShortcut(.cancelAction).buttonStyle(.bordered).controlSize(.large)
            Text("Press Esc to show the display again.").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .environment(\.colorScheme, .dark)
    }
}

private struct DisplayCoverView: View {
    @StateObject private var cover = QDisplayCover()
    @State private var duration = QCoverDuration.thirtySeconds

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("The selected display goes black on this Mac, with a countdown and a Stop button. A full-display share normally shows the same cover.")
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    if cover.screens.isEmpty {
                        Text("No display available.").foregroundStyle(.secondary)
                    } else {
                        Picker("Display", selection: $cover.selection) {
                            ForEach(cover.screens) { Text($0.name).tag($0.id) }
                        }.pickerStyle(.menu)
                    }
                    Picker("Duration", selection: $duration) {
                        ForEach(QCoverDuration.allCases, id: \.self) { Text($0.title) }
                    }.pickerStyle(.segmented)
                }
                .padding(8)
            }
            .disabled(cover.interval != nil)
            VStack(alignment: .leading, spacing: 6) {
                Label("Window and app shares can bypass this cover", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text("This tool cannot block screenshots or recording. Other displays and system alerts may remain visible. Stop sharing in your meeting app before opening private content.")
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                if let interval = cover.interval {
                    Button("Stop cover") { cover.stop() }.buttonStyle(.borderedProminent)
                    Text(timerInterval: interval, showsHours: false).monospacedDigit()
                } else {
                    Button {
                        cover.start(duration: duration)
                    } label: { Label("Cover display", systemImage: "eye.slash") }
                    .buttonStyle(.borderedProminent)
                    .disabled(cover.screens.isEmpty)
                }
            }
            Text("Press Esc while the cover has focus or click Stop cover. Switching tools, hiding QUANT or putting the display to sleep also closes the cover.")
                .foregroundStyle(.secondary)
            if !cover.message.isEmpty { Text(cover.message) }
        }
        .onAppear { cover.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            cover.refresh()
        }
        .onReceive(QCoverEvents.interruptions(app: .default, workspace: NSWorkspace.shared.notificationCenter)) { _ in
            cover.interruptIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { event in
            cover.visibilityChanged(event.object as? QCoverPanel)
        }
        .onDisappear { cover.stop() }
    }
}
