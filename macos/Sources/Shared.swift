// Build with full Xcode for SwiftUI macros: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc ...
import AppKit
import ApplicationServices
import SwiftUI
import UniformTypeIdentifiers
import Foundation

struct QError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// AX permission for a specific app does not imply permission to post
/// system-wide events. Only an explicit user action can request either.
enum QInputAccess: Equatable {
    case pointer
    case buttons(bundleID: String?)

    var granted: Bool { check(prompt: false) }

    @discardableResult
    func request() -> Bool { check(prompt: true) }

    private func check(prompt: Bool) -> Bool {
        switch self {
        case .pointer:
            return prompt ? CGRequestPostEventAccess() : CGPreflightPostEventAccess()
        case .buttons(let bundleID):
            var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
            // The target key only exists in the macOS 27.3 SDK and later.
            #if QUANT_AX_TARGETS
            if #available(macOS 27.3, *), let bundleID, !bundleID.isEmpty {
                options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = bundleID
            }
            #endif
            return AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
    }
}

/// Informational only. The only approval gate for CGEvent.post is the
/// event-posting preflight, even if Accessibility reports broad access.
enum QPointerHint: Equatable {
    case unavailable, someApps, trusted

    init(anyAX: Bool, allAX: Bool?) {
        if allAX == true { self = .trusted }
        else if !anyAX { self = .unavailable }
        else if allAX == false { self = .someApps }
        else { self = .trusted }
    }

    static func diagnose() -> Self {
        let any = AXIsProcessTrusted()
        #if QUANT_AX_TARGETS
        if #available(macOS 27.3, *) {
            let options: [String: Any] = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false,
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications
            ]
            return .init(anyAX: any, allAX: AXIsProcessTrustedWithOptions(options as CFDictionary))
        }
        #endif
        return .init(anyAX: any, allAX: nil)
    }

    var explanation: String {
        switch self {
        case .unavailable:
            "macOS reports no input access for this copy of QUANT. A previous build can have the same name."
        case .someApps:
            "macOS reports app-specific access. Moving the pointer across apps requires permission to send system-wide events."
        case .trusted:
            "macOS reports Accessibility access but still blocks pointer events. Quit and reopen this copy of QUANT, then check again."
        }
    }
}

/// Local ad hoc builds can differ from a previously approved copy at the
/// same path. Make the running bundle easy to identify and select again.
struct QRunningCopy: View {
    private var app: URL { Bundle.main.bundleURL }
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                    Text("QUANT · Build \(build)").fontWeight(.medium)
                }
                Button("Show in Finder", systemImage: "folder") { Q.reveal(app) }
                Button(copied ? "Path copied" : "Copy app path", systemImage: "doc.on.doc") {
                    Q.copy(app.path)
                    copied = true
                }
            }
            DisclosureGroup("Already enabled in Settings?") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("macOS can show an older build as enabled. Remove only the outdated QUANT entry with −. Use + and ⇧⌘G to add this copy, then check again.")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: app.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }.padding(.top, 4)
            }
        }.font(.callout)
    }
}

struct QAccessibilitySetup: View {
    @Binding var granted: Bool
    var access: QInputAccess = .buttons(bundleID: nil)
    var showRequest = true
    @State private var checked = false
    @State private var requested = false
    @State private var hint: QPointerHint?
    @State private var settingsUnavailable = false

    private var modern: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }
    private var instructions: String {
        if modern {
            return access == .pointer
                ? "Review QUANT under Privacy & Security → System & App Protection Override. System-wide control is powerful. Only allow it for an app you trust."
                : "In Privacy & Security → System & App Protection Override, allow QUANT to control just the app you selected."
        }
        return "Review this copy of QUANT under System Settings → Privacy & Security → Accessibility."
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                Label(access == .pointer ? "Pointer events blocked by macOS" : "App control needs permission",
                      systemImage: "lock.fill").font(.headline)
                Text(instructions).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Check again") { checked = true; check(diagnose: true) }
                    if showRequest {
                        Button("Request access…") {
                            requested = true
                            access.request()
                            checked = true
                            check(diagnose: true)
                        }
                    }
                    Button("Privacy & Security…") {
                        requested = true
                        let path = modern ? "com.apple.settings.PrivacySecurity.extension" : "com.apple.preference.security?Privacy_Accessibility"
                        if let url = URL(string: "x-apple.systempreferences:" + path) {
                            settingsUnavailable = !NSWorkspace.shared.open(url)
                        }
                    }
                }
                if settingsUnavailable {
                    Text("Open System Settings from the Apple menu and choose Privacy & Security.").font(.callout)
                }
                if checked && !granted {
                    Text(hint?.explanation ?? "macOS still blocks control of this app. Verify the selected app and the running copy of QUANT.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                QRunningCopy()
            }
            .padding(7).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            check(diagnose: checked)
        }
        .task(id: access) {
            checked = false
            hint = nil
            check()
        }
        .task(id: requested) {
            guard requested else { return }
            for _ in 0..<90 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !granted else { return }
                check()
            }
            requested = false
        }
    }

    private func check(diagnose: Bool = false) {
        granted = access.granted
        if diagnose && !granted && access == .pointer { hint = QPointerHint.diagnose() }
    }
}

enum Q {
    static var outputDirectory: URL {
        if let location = UserDefaults.standard.string(forKey: "outputDirectory"), location.hasPrefix("/") {
            return URL(fileURLWithPath: location, isDirectory: true)
        }
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        return (movies ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("QUANT", isDirectory: true)
    }

    /// The UUID also keeps simultaneous exports and jobs with identical names separate.
    static func uniqueOutput(_ stem: String, ext: String) throws -> URL {
        let directory = outputDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clean = stem.components(separatedBy: CharacterSet(charactersIn: "/:\0").union(.controlCharacters))
            .joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        var prefix = String(clean.prefix(120))
        while prefix.utf8.count > 160 { prefix.removeLast() }
        var result = directory.appendingPathComponent((prefix.isEmpty ? "QUANT" : prefix)
                                                       + "-" + UUID().uuidString.prefix(8).lowercased())
        if !ext.isEmpty {
            guard ext.utf8.count < 48, !ext.contains("/"), !ext.contains(":"), !ext.contains("\0") else {
                throw QError("Choose a valid file extension.")
            }
            result.appendPathExtension(ext)
        }
        return result
    }

    static var toolDirectory: URL? { Bundle.main.resourceURL?.appendingPathComponent("tools", isDirectory: true) }
    static let folders = ["/opt/homebrew/opt/ffmpeg-full/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static var hasStemModels: Bool {
        guard let tools = toolDirectory else { return false }
        let model = "sherpa-onnx-spleeter-2stems-int8/"
        return ["libonnxruntime.dylib", model + "vocals.int8.onnx", model + "accompaniment.int8.onnx"]
            .allSatisfy { FileManager.default.isReadableFile(atPath: tools.appendingPathComponent($0).path) }
    }
    static func executable(_ name: String) -> URL? {
        let fm = FileManager.default
        if name.hasPrefix("/") {
            return fm.isExecutableFile(atPath: name) ? URL(fileURLWithPath: name) : nil
        }
        guard !name.contains("/"), !name.isEmpty else { return nil }
        if let tools = toolDirectory {
            let item = tools.appendingPathComponent(name)
            let needs27 = ["ffmpeg", "ffprobe"].contains(name)
                && fm.fileExists(atPath: tools.appendingPathComponent("ffmpeg.macos27").path)
            if (!needs27 || ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27)
                && fm.isExecutableFile(atPath: item.path) { return item }
        }
        var paths = folders.map { $0 + "/" + name }
        if name == "soffice" { paths.insert("/Applications/LibreOffice.app/Contents/MacOS/soffice", at: 0) }
        return paths.first { fm.isExecutableFile(atPath: $0) }.map { URL(fileURLWithPath: $0) }
    }
    /// Avoid a nested modal event loop. AppKit restores focus when the sheet
    /// ends, including when a file is selected from the Go to Folder panel.
    @MainActor static func presentChooser(_ panel: NSOpenPanel,
                                          completion: @escaping @MainActor ([URL]) -> Void) {
        // The first click after launch can arrive before AppKit assigns the key window.
        guard let parent = NSApp.mainWindow ?? NSApp.keyWindow ?? NSApp.windows.first(where: {
                  $0.canBecomeMain && $0.isVisible && !$0.isMiniaturized && !($0 is NSPanel)
              }),
              parent.attachedSheet == nil else { return }
        panel.beginSheetModal(for: parent) { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            completion(panel.urls)
        }
    }

    @MainActor static func pickFiles(_ types: [UTType] = [.item], multiple: Bool = false,
                                     completion: @escaping @MainActor ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = types
        presentChooser(panel, completion: completion)
    }

    @MainActor static func pickFile(_ types: [UTType] = [.item],
                                    completion: @escaping @MainActor (URL) -> Void) {
        pickFiles(types) { urls in
            if let file = urls.first { completion(file) }
        }
    }

    @MainActor static func pickFolder(_ completion: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        presentChooser(panel) { urls in
            if let folder = urls.first { completion(folder) }
        }
    }
    @MainActor static func copy(_ string: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(string, forType: .string)
    }
    @MainActor static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    private static let jobs = CommandPool()
    static func prepareForQuit() async { await jobs.shutdown() }

    static func run(_ name: String, _ arguments: [String]) async throws -> String {
        guard let executableURL = executable(name) else {
            throw QError("Could not find \(name). Check the tools in Settings.")
        }
        let job = CommandJob()
        try jobs.register(job)
        defer { jobs.finished(job) }
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { continuation.resume(returning: try job.execute(executableURL, arguments)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { job.cancel() })
    }
}

/// Closing a window may discard its task before onDisappear is called.
/// Keep every command alive through shutdown so its temporary folder is removed.
private final class CommandPool: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [ObjectIdentifier: CommandJob] = [:]
    private var quitting = false

    func register(_ job: CommandJob) throws {
        try lock.withLock {
            guard !quitting else { throw CancellationError() }
            running[ObjectIdentifier(job)] = job
        }
    }

    func finished(_ job: CommandJob) {
        lock.withLock { running[ObjectIdentifier(job)] = nil }
    }

    func shutdown() async {
        let outstanding = lock.withLock {
            quitting = true
            return Array(running.values)
        }
        outstanding.forEach { $0.cancel() }
        let start = ContinuousClock.now
        while !lock.withLock({ running.isEmpty }) {
            if ContinuousClock.now - start > .seconds(4) { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// File-backed streams avoid blocking a converter that writes verbose diagnostics to stderr.
private final class CommandJob: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let process = Process()

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return }
        cancelled = true
        guard process.isRunning else { return }
        process.terminate()
        // Allow our Rust helper to reap its children and clean partial exports.
        // A command that ignores SIGTERM must not linger after QUANT exits.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.process.isRunning { _ = Darwin.kill(self.process.processIdentifier, SIGKILL) }
            }
        }
    }
    func execute(_ executable: URL, _ args: [String]) throws -> String {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("QUANT-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        func stream(_ name: String) throws -> FileHandle {
            let file = scratch.appendingPathComponent(name)
            guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw QError("Could not create a temporary file.")
            }
            return try FileHandle(forUpdating: file)
        }
        let output = try stream("out")
        let errors = try stream("err")
        defer { try? output.close(); try? errors.close() }
        process.executableURL = executable
        process.arguments = args
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Q.folders.joined(separator: ":")
        environment["ORT_DISABLE_TELEMETRY"] = "1"
        process.environment = environment
        lock.lock()
        if cancelled { lock.unlock(); throw CancellationError() }
        do { try process.run() } catch { lock.unlock(); throw error }
        lock.unlock()
        process.waitUntilExit()
        lock.lock()
        let interrupted = cancelled
        lock.unlock()
        if interrupted { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            let length = try errors.seekToEnd()
            try errors.seek(toOffset: length > 2500 ? length - 2500 : 0)
            let text = String(decoding: try errors.readToEnd() ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw QError(text.isEmpty ? "\(executable.lastPathComponent) stopped (\(process.terminationStatus))." : text)
        }
        try output.seek(toOffset: 0)
        return String(decoding: try output.read(upToCount: 16_777_216) ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ResultFile: View {
    let url: URL
    // Unknown files can still be revealed in Finder for inspection.
    static func canOpen(_ url: URL) -> Bool {
        guard url.isFileURL, let type = UTType(filenameExtension: url.pathExtension),
              url.pathExtension.lowercased() == "txt" ||
                [.audio, .movie, .image, .pdf].contains(where: { type.conforms(to: $0) }) else { return false }
        // URL resource values may still describe a file that has since been replaced.
        var metadata = stat()
        return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
            && metadata.st_mode & 0o111 == 0
    }
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
            Spacer(minLength: 4)
            if Self.canOpen(url) {
                Button("Open") { if Self.canOpen(url) { NSWorkspace.shared.open(url) } }
            }
            Button("Show in Finder") { Q.reveal(url) }
        }
        .padding(12)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
    }
}

// SwiftUI draws one tick per step. Keep precise input without constructing
// hundreds of tick marks on each audio or colour adjustment panel.
struct QStepSlider<Value: BinaryFloatingPoint>: NSViewRepresentable {
    let label: String
    let value: Binding<Value>
    let range: ClosedRange<Value>
    let step: Double
    let unit: String

    init(_ label: String, value: Binding<Value>, in range: ClosedRange<Value>, step: Double = 1, unit: String = "") {
        self.label = label
        self.value = value
        self.range = range
        self.step = step
        self.unit = unit
    }

    func makeNSView(context: Context) -> QStepControl {
        let slider = QStepControl()
        slider.isVertical = false
        slider.isContinuous = true
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return slider
    }

    func updateNSView(_ slider: QStepControl, context: Context) {
        if slider.isEnabled != context.environment.isEnabled { slider.isEnabled = context.environment.isEnabled }
        slider.configure(label, range: Double(range.lowerBound)...Double(range.upperBound),
                         step: step, unit: unit, value: Double(value.wrappedValue)) { [value] next in
            if value.wrappedValue != Value(next) { value.wrappedValue = Value(next) }
        }
    }
}

final class QStepControl: NSSlider {
    private var step = 1.0
    private var unit = ""
    private var changed: (Double) -> Void = { _ in }

    func configure(_ label: String, range: ClosedRange<Double>, step: Double, unit: String,
                   value: Double, changed: @escaping (Double) -> Void) {
        if target == nil {
            target = self
            action = #selector(moved)
            setAccessibilityElement(true)
            setAccessibilityRole(.slider)
        }
        if minValue != range.lowerBound { minValue = range.lowerBound }
        if maxValue != range.upperBound { maxValue = range.upperBound }
        self.step = step
        self.unit = unit
        self.changed = changed
        if altIncrementValue != step { altIncrementValue = step }
        if accessibilityLabel() != label { setAccessibilityLabel(label) }
        if doubleValue != value { doubleValue = value }
    }

    @objc private func moved() { apply(doubleValue) }

    private func apply(_ value: Double) {
        guard isEnabled, value.isFinite else { return }
        let scale = 1 / step
        let tick = (min(maxValue, max(minValue, value)) * scale).rounded()
        let snapped = tick == 0 ? 0 : tick / scale
        let adjusted = doubleValue != snapped
        if adjusted { doubleValue = snapped }
        changed(snapped)
        if adjusted { NSAccessibility.post(element: self, notification: .valueChanged) }
    }

    override func keyDown(with event: NSEvent) {
        guard let key = event.specialKey, event.modifierFlags.intersection([.control, .command, .option]).isEmpty,
              adjust(key) else { super.keyDown(with: event); return }
    }

    func adjust(_ key: NSEvent.SpecialKey) -> Bool {
        guard isEnabled else { return false }
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        switch key {
        case .upArrow: apply(doubleValue + step)
        case .downArrow: apply(doubleValue - step)
        case .rightArrow: apply(doubleValue + (rtl ? -step : step))
        case .leftArrow: apply(doubleValue + (rtl ? step : -step))
        default: return false
        }
        return true
    }

    override func accessibilityValue() -> Any? { doubleValue }
    override func accessibilityMinValue() -> Any? { minValue }
    override func accessibilityMaxValue() -> Any? { maxValue }
    override func accessibilityPerformIncrement() -> Bool { adjust(.upArrow) }
    override func accessibilityPerformDecrement() -> Bool { adjust(.downArrow) }
    override func setAccessibilityValue(_ value: Any?) {
        if let number = value as? NSNumber { apply(number.doubleValue) }
    }
    override func accessibilityValueDescription() -> String? {
        let text = doubleValue.formatted(.number.precision(.fractionLength(step < 1 ? 2 : 0)))
        return unit.isEmpty ? text : text + " " + unit
    }
}
