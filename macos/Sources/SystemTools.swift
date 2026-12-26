import Accelerate
import AppKit
import ApplicationServices
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct SystemPanel: View {
    let id: String

    @ViewBuilder var body: some View {
        switch id {
        case "netcheck": NetworkQualityView()
        case "clicker": AutoClickerView()
        case "display": DisplayColourView()
        default: EmptyView()
        }
    }
}

// MARK: - Internet speed

struct SystemNetworkReport {
    let downloadMbps, uploadMbps, latencyMS, responsiveness: Double?
    let interface: String?

    private struct Output: Decodable {
        let dl_throughput, ul_throughput, base_rtt, responsiveness: Double?
        let interface_name, error_domain: String?
        let error_code: Int?
    }

    /// Keep the system tool and arguments fixed. Tests can supply an isolated
    /// runner without changing where the production speed test connects.
    static func measure(run: (String, [String]) async throws -> String = Q.run) async throws -> Self {
        try Task.checkCancellation()
        let output = try await run("/usr/bin/networkQuality", ["-M", "15", "-c"])
        try Task.checkCancellation()
        return try Self(json: output)
    }

    init(json: String) throws {
        guard let output = try? JSONDecoder().decode(Output.self, from: Data(json.utf8)) else {
            throw QError("macOS returned an unreadable network test result.")
        }
        if (output.error_code ?? 0) != 0 || (output.error_code == nil && output.error_domain != nil) {
            let detail = [output.error_domain ?? "networkQuality", output.error_code.map(String.init)]
                .compactMap { $0 }.joined(separator: " ")
            throw QError("The speed test failed (\(detail)). Check your connection and try again.")
        }
        func valid(_ measurement: Double?) -> Double? {
            measurement.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        }
        // networkQuality -c reports decimal bits/s, idle round-trip time in ms and loaded RPM.
        downloadMbps = valid(output.dl_throughput).map { $0 / 1_000_000 }
        uploadMbps = valid(output.ul_throughput).map { $0 / 1_000_000 }
        latencyMS = valid(output.base_rtt)
        responsiveness = valid(output.responsiveness)
        interface = output.interface_name
        guard downloadMbps != nil || uploadMbps != nil || latencyMS != nil || responsiveness != nil else {
            throw QError("No measurements were available. Check your connection and try again.")
        }
    }

    static func format(_ value: Double?) -> String {
        guard let value else { return "—" }
        if value > 0, value < 0.001 { return "<" + 0.001.formatted(.number.precision(.fractionLength(3))) }
        return value.formatted(.number.precision(.fractionLength(0...(value < 1 ? 3 : 2))))
    }

    var summary: String {
        let rows = [("Download", downloadMbps, "Mbps"), ("Upload", uploadMbps, "Mbps"),
                    ("Idle latency", latencyMS, "ms"), ("Responsiveness", responsiveness, "RPM")]
        return rows.compactMap { name, value, unit in
            value.map { "\(name)  \(Self.format($0)) \(unit)" }
        }.joined(separator: "\n")
    }
}

private struct NetworkQualityView: View {
    @State private var test: Task<Void, Never>?
    @State private var started = Date()
    @State private var report: SystemNetworkReport?
    @State private var message = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                HStack(alignment: .top, spacing: 12) {
                    metric("Download", report?.downloadMbps, "Mbps")
                    Divider()
                    metric("Upload", report?.uploadMbps, "Mbps")
                    Divider()
                    metric("Idle latency", report?.latencyMS, "ms")
                    Divider()
                    metric("Responsiveness", report?.responsiveness, "RPM")
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
            }

            Text("Apple’s networkQuality test uploads and downloads data simultaneously for up to 15 seconds. A sustained 100 Mbps in one direction uses about 188 MB in 15 seconds. Faster connections can use gigabytes of your data plan.")
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                if let test {
                    ProgressView().controlSize(.small)
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text("Testing connection · \(max(0, Int(context.date.timeIntervalSince(started)))) s")
                            .monospacedDigit()
                    }
                    Spacer()
                    Button("Cancel") { test.cancel() }
                } else {
                    Button(report == nil ? "Start speed test" : "Test again", action: start)
                        .buttonStyle(.borderedProminent)
                    if let report {
                        Button(copied ? "Copied" : "Copy results") {
                            Q.copy(report.summary)
                            copied = true
                        }
                        Spacer()
                        if let name = report.interface {
                            Text("Interface \(name)").foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if !message.isEmpty { Text(message).textSelection(.enabled) }
            Text("Idle latency measures round-trip time without heavy traffic. Responsiveness counts round trips per minute (RPM) under load. Higher RPM is better.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear { test?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            test?.cancel()
        }
    }

    private func metric(_ name: String, _ value: Double?, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.callout).foregroundStyle(.secondary)
            Text(SystemNetworkReport.format(value))
                .font(.title.weight(.semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func start() {
        guard test == nil else { return }
        report = nil
        message = ""
        copied = false
        started = Date()
        test = Task {
            defer { test = nil }
            do {
                let result = try await SystemNetworkReport.measure()
                try Task.checkCancellation()
                report = result
            } catch {
                message = Task.isCancelled ? "Test cancelled." : error.localizedDescription
            }
        }
    }
}

// MARK: - Display colour

/// Shared tone curve for local previews and explicit, temporary display adjustments.
struct SystemTonePreview: Equatable, Codable {
    var shadows = 0.0
    var highlights = 0.0
    var gamma = 1.0
    var warmth = 0.0

    var valid: Bool {
        (0.6...1.8).contains(gamma) && [shadows, highlights, warmth].allSatisfy { (-100...100).contains($0) }
    }

    func channel(_ input: Double, temperature: Double) -> Double {
        let x = pow(min(1, max(0, input)), 1 / max(0.1, gamma))
        let lift = 0.009 * (shadows * pow(1 - x, 2) + highlights * x * x)
        let adjusted = x + x * (1 - x) * lift
        return min(1, max(0, adjusted * (1 - max(0, temperature * warmth) / 500)))
    }

    func colour(_ rgb: (Double, Double, Double)) -> Color {
        Color(.sRGB, red: channel(rgb.0, temperature: -1), green: channel(rgb.1, temperature: 0),
              blue: channel(rgb.2, temperature: 1))
    }
}

/// Compose the same slider curve used for photos with each calibrated channel.
/// Preserve the unmodified samples separately for an exact, display-local restore.
struct SystemDisplayTable: Equatable {
    let red, green, blue: [CGGammaValue]

    var valid: Bool {
        (2...65_536).contains(red.count) && red.count == green.count && red.count == blue.count &&
            [red, green, blue].allSatisfy { values in
                values.allSatisfy { (0...1).contains($0) } && values[0] < values[values.count - 1]
            }
    }

    func adjusted(_ tone: SystemTonePreview) throws -> Self {
        guard valid, tone.valid else { throw QError("Invalid colour settings. Use the preview instead.") }
        guard tone != .init() else { return self }
        func map(_ values: [CGGammaValue], _ temperature: Double) -> [CGGammaValue] {
            let last = values.count - 1
            return values.indices.map { i in
                let x = tone.channel(Double(i) / Double(last), temperature: temperature) * Double(last)
                let lower = Int(x)
                let fraction = Float(x - Double(lower))
                return values[lower] + (values[min(last, lower + 1)] - values[lower]) * fraction
            }
        }
        let result = Self(red: map(red, -1), green: map(green, 0), blue: map(blue, 1))
        guard result.valid else { throw QError("This display cannot safely apply those settings.") }
        return result
    }

    // Drivers may quantize the first read after a write. Once verified, compare
    // the actual readback exactly to avoid replacing a subsequent external edit.
    func matchesWrite(_ other: Self) -> Bool {
        red.count == other.red.count && valid && other.valid &&
            zip([red, green, blue], [other.red, other.green, other.blue]).allSatisfy { a, b in
                zip(a, b).allSatisfy { abs($0 - $1) <= 1.0 / 255 }
            }
    }
}

struct SystemDisplayTarget: Equatable {
    let id: CGDirectDisplayID
    let uuid: String
    let profile: Data
}

@MainActor
protocol SystemDisplayDevice {
    func identify(_ id: CGDirectDisplayID) throws -> SystemDisplayTarget
    func read(_ id: CGDirectDisplayID) throws -> SystemDisplayTable
    func write(_ table: SystemDisplayTable, to target: SystemDisplayTarget) throws
}

private struct MacDisplayDevice: SystemDisplayDevice {
    func identify(_ id: CGDirectDisplayID) throws -> SystemDisplayTarget {
        guard id != 0, CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else {
            throw QError("The display is disconnected or asleep.")
        }
        guard CGDisplayIsInMirrorSet(id) == 0, CGDisplayIsInHWMirrorSet(id) == 0 else {
            throw QError("Turn off mirroring to adjust just this display.")
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let profile = CGDisplayCopyColorSpace(id).copyICCData() as Data?, !profile.isEmpty else {
            throw QError("macOS could not identify this display and its colour profile.")
        }
        return SystemDisplayTarget(id: id, uuid: CFUUIDCreateString(nil, uuid) as String, profile: profile)
    }

    func read(_ id: CGDirectDisplayID) throws -> SystemDisplayTable {
        let capacity = CGDisplayGammaTableCapacity(id)
        guard (2...65_536).contains(capacity) else {
            throw QError("This display does not expose adjustable colour curves.")
        }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red, blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, capacity, &red, &green, &blue, &count) == .success,
              (2...capacity).contains(count) else {
            throw QError("macOS could not read this display’s colour curves.")
        }
        let n = Int(count)
        return SystemDisplayTable(red: Array(red.prefix(n)), green: Array(green.prefix(n)), blue: Array(blue.prefix(n)))
    }

    func write(_ table: SystemDisplayTable, to target: SystemDisplayTarget) throws {
        guard table.valid, try identify(target.id) == target else {
            throw QError("The display or profile changed. Check Displays in System Settings.")
        }
        guard CGSetDisplayTransferByTable(target.id, UInt32(table.red.count), table.red, table.green, table.blue) == .success else {
            throw QError("macOS declined this adjustment. Use the preview or open Displays.")
        }
    }
}

/// One session for QUANT's single tool window. Cleanup also runs synchronously
/// from the app delegate, independently of SwiftUI teardown order.
@MainActor
final class SystemDisplayAdjustment: ObservableObject {
    static let shared = SystemDisplayAdjustment(device: MacDisplayDevice())
    static let testSeconds = 15

    private struct Change {
        let target: SystemDisplayTarget
        let original: SystemDisplayTable
        var applied: SystemDisplayTable
        var verified = false
    }

    enum Phase: Equatable { case preview, testing(Int), kept, restoreNeeded }
    @Published private(set) var phase = Phase.preview
    @Published private(set) var message = ""
    @Published private(set) var unavailable = ""
    private let device: SystemDisplayDevice
    private var selected: SystemDisplayTarget?
    private var change: Change?
    private var timer: Task<Void, Never>?
    private var deadline: ContinuousClock.Instant?

    init(device: SystemDisplayDevice) { self.device = device }

    var active: Bool { phase != .preview }
    var canApply: Bool { selected != nil && !active }

    func select(_ id: CGDirectDisplayID) {
        if let change, change.target.id != id || phase == .restoreNeeded { restore() }
        if selected?.id != id && !active { message = "" }
        selected = nil
        do {
            let target = try device.identify(id)
            let current = try device.read(id)
            guard current.valid else { throw QError("The current colour curves cannot be backed up safely.") }
            if let change, change.target.id == id, phase != .restoreNeeded,
               change.target != target || change.applied != current {
                finish("Display settings changed elsewhere. QUANT left them untouched.")
            }
            selected = target
            unavailable = ""
        } catch {
            if change != nil && phase != .restoreNeeded { restore() }
            unavailable = "Preview only. " + error.localizedDescription
        }
    }

    func apply(_ tone: SystemTonePreview, to id: CGDirectDisplayID,
               wait: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
                   try await Task.sleep(until: $0, clock: .continuous)
               }) {
        guard !active, let target = selected, target.id == id, tone != .init() else { return }
        do {
            guard try device.identify(id) == target else {
                select(id)
                throw QError("Display settings changed. Check the selected display before applying again.")
            }
            let original = try device.read(id)
            let adjusted = try original.adjusted(tone)
            guard adjusted != original else { throw QError("These settings have no effect on this display.") }
            change = Change(target: target, original: original, applied: adjusted)
            try device.write(adjusted, to: target)
            let actual = try device.read(id)
            guard actual != original, actual.matchesWrite(adjusted) else {
                throw QError("macOS did not confirm the adjustment. Use the preview or open Displays.")
            }
            change?.applied = actual
            change?.verified = true
            message = ""
            let seconds = Self.testSeconds
            phase = .testing(seconds)
            let start = ContinuousClock.now
            deadline = start.advanced(by: .seconds(seconds))
            timer = Task { [weak self] in
                do {
                    for elapsed in 1...seconds {
                        try Task.checkCancellation()
                        try await wait(start.advanced(by: .seconds(elapsed)))
                        try Task.checkCancellation()
                        if elapsed < seconds { self?.phase = .testing(seconds - elapsed) }
                    }
                } catch {
                    if Task.isCancelled { return }
                }
                self?.restore()
            }
        } catch {
            restore()
            if !active { message = error.localizedDescription }
        }
    }

    func keep() {
        guard case .testing = phase, let deadline else { return }
        guard ContinuousClock.now < deadline else { restore(); return }
        stopTimer()
        phase = .kept
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        deadline = nil
    }

    private func finish(_ status: String) {
        stopTimer()
        change = nil
        phase = .preview
        message = status
    }

    func restore() {
        guard let change else { return }
        stopTimer()
        let id = change.target.id
        do {
            guard try device.identify(id) == change.target else {
                finish("The display or profile changed. QUANT left the new settings untouched.")
                return
            }
            let current = try device.read(id)
            guard current.valid else { throw QError("macOS returned unreadable colour curves.") }
            if current != change.original {
                guard current == change.applied || (!change.verified && current.matchesWrite(change.applied)) else {
                    finish("Display settings changed elsewhere. QUANT left them untouched.")
                    return
                }
                try device.write(change.original, to: change.target)
                let restored = try device.read(id)
                guard restored != current, restored.matchesWrite(change.original) else {
                    throw QError("macOS did not confirm the original colours.")
                }
            }
            finish("Original colours restored.")
        } catch {
            // Keep the backup for Retry, reconnect, tool exit and quit.
            phase = .restoreNeeded
            message = "Couldn’t restore the display. " + error.localizedDescription
        }
    }
}

/// Store only slider values. No photo data, paths or monitor IDs are persisted.
struct SystemToneLibrary {
    struct Preset: Identifiable, Codable, Equatable {
        let name: String
        let tone: SystemTonePreview
        var id: String { name.lowercased() }
    }

    private(set) var items: [Preset] = []

    init() {}

    init(data: Data) throws {
        if data.isEmpty { return }
        for item in try JSONDecoder().decode([Preset].self, from: data).reversed() {
            try save(item.tone, named: item.name)
        }
    }

    func encoded() throws -> Data { try JSONEncoder().encode(items) }

    func find(_ name: String) -> Preset? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.first { $0.id == key }
    }

    mutating func save(_ tone: SystemTonePreview, named rawName: String) throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw QError("Enter a preset name of 1–60 characters on a single line.")
        }
        guard tone.valid else { throw QError("This preset has invalid slider values.") }
        let item = Preset(name: name, tone: tone)
        remove(item)
        items.insert(item, at: 0)
    }

    mutating func remove(_ preset: Preset) { items.removeAll { $0.id == preset.id } }
}

/// One bounded, orientation-corrected sRGB thumbnail shared by both previews.
struct SystemPreviewPhoto {
    let original: CGImage
    private let pixels: Data
    private static let flags = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue).union(.byteOrder32Big)

    static func load(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw QError("Choose a local image in a supported format.")
        }
        return try Self(source: source)
    }

    init(source: CGImageSource) throws {
        let maxSide = 1440
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 400_000_000 / h else {
            throw QError("Choose a valid photo up to 400 megapixels.")
        }
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxSide, max(w, h))
        ] as CFDictionary),
              (1...maxSide).contains(thumbnail.width), (1...maxSide).contains(thumbnail.height) else {
            throw QError("Could not decode this photo for preview.")
        }
        try Task.checkCancellation()
        let width = thumbnail.width, height = thumbnail.height
        var data = Data(count: width * height * 4)
        let status = data.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(height),
                                       width: vImagePixelCount(width), rowBytes: width * 4)
            // A nil colour space in vImage_CGImageFormat requests sRGB for RGB formats.
            var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: nil,
                                               bitmapInfo: Self.flags, version: 0, decode: nil, renderingIntent: .defaultIntent)
            return vImageBuffer_InitWithCGImage(&buffer, &format, nil, thumbnail, vImage_Flags(kvImageNoAllocate))
        }
        guard status == kvImageNoError else { throw QError("Could not convert this photo to sRGB.") }
        pixels = data
        original = try Self.image(data, width, height)
    }

    private static func image(_ data: Data, _ width: Int, _ height: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: flags,
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw QError("Could not create the photo preview.") }
        return image
    }

    func adjusted(_ tone: SystemTonePreview) async throws -> CGImage {
        try Task.checkCancellation()
        guard tone != .init() else { return original }
        guard tone.valid else { throw QError("Invalid preview settings.") }
        func table(_ temperature: Double) -> [UInt8] {
            (0...255).map { UInt8((tone.channel(Double($0) / 255, temperature: temperature) * 255).rounded()) }
        }
        var data = pixels
        let status = data.withUnsafeMutableBytes { bytes in
            var buffer = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(original.height),
                                       width: vImagePixelCount(original.width), rowBytes: original.bytesPerRow)
            var output = buffer
            // The input is straight RGBA. Remap RGB in place and preserve alpha.
            return vImageTableLookUp_ARGB8888(&buffer, &output, table(-1), table(0), table(1),
                                              Array(UInt8.min...UInt8.max), vImage_Flags(kvImageNoFlags))
        }
        guard status == kvImageNoError else { throw QError("Could not apply the preview settings.") }
        try Task.checkCancellation()
        return try Self.image(data, original.width, original.height)
    }
}

/// One render in flight and one replaceable request. A continuous slider
/// gesture must still update the photo before the pointer is released.
@MainActor
final class SystemToneRenderer {
    private var pending: SystemTonePreview?
    private var nextFrame = ContinuousClock.now

    func request(_ tone: SystemTonePreview) { pending = tone }

    func render(_ photo: SystemPreviewPhoto, publish: (CGImage) -> Void) async throws {
        while pending != nil {
            try Task.checkCancellation()
            if nextFrame > .now { try await Task.sleep(until: nextFrame, clock: .continuous) }
            try Task.checkCancellation()
            guard let tone = pending else { return }
            pending = nil
            nextFrame = .now.advanced(by: .milliseconds(16))
            let frame = try await photo.adjusted(tone)
            try Task.checkCancellation()
            publish(frame)
        }
    }
}

/// A separate preview window, never a gamma table or a system-wide overlay.
/// The injected wait and close closures let tests run without a display.
@MainActor
final class SystemPreviewSession: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var remaining = 0
    private var timer: Task<Void, Never>?
    private var dismiss: (() -> Void)?

    func start(wait: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }, dismiss: @escaping () -> Void) {
        stop()
        self.dismiss = dismiss
        remaining = 10
        let start = ContinuousClock.now
        timer = Task { [weak self] in
            do {
                for elapsed in 1...10 {
                    try Task.checkCancellation()
                    try await wait(start.advanced(by: .seconds(elapsed)))
                    try Task.checkCancellation()
                    self?.remaining = 10 - elapsed
                }
            } catch {
                if Task.isCancelled { return }
            }
            self?.stop()
        }
    }

    func stop() {
        guard timer != nil || dismiss != nil else { return }
        timer?.cancel()
        timer = nil
        remaining = 0
        let close = dismiss
        dismiss = nil
        close?()
    }

    func windowWillClose(_ notification: Notification) {
        dismiss = nil
        stop()
    }
}

private struct DisplayColourView: View {
    @State private var screens = [NSScreen]()
    @State private var selected = 0
    @State private var preview = SystemTonePreview()
    @State private var settingsError = false
    @AppStorage("display.tonePresets.v1") private var storedPresets = Data()
    @State private var library = SystemToneLibrary()
    @State private var presetName = ""
    @State private var presetStatus = ""
    @State private var confirmDelete = false
    @State private var unreadablePresets = false
    @State private var confirmReset = false
    @State private var photo: SystemPreviewPhoto?
    @State private var adjusted: CGImage?
    @State private var imageTask: Task<Void, Never>?
    @State private var renderer = SystemToneRenderer()
    @State private var imageError = ""
    @StateObject private var session = SystemPreviewSession()

    @ObservedObject private var adjustment = SystemDisplayAdjustment.shared

    private func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private var selectedID: CGDirectDisplayID {
        screens.indices.contains(selected) ? displayID(screens[selected]) : 0
    }

    private var displayControls: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                if screens.indices.contains(selected) {
                    let screen = screens[selected]
                    if screens.count > 1 {
                        Picker("Display", selection: $selected) {
                            ForEach(screens.indices, id: \.self) { index in
                                Text("\(index + 1) · \(screens[index].localizedName)").tag(index)
                            }
                        }
                        .disabled(adjustment.active)
                    } else {
                        Label(screen.localizedName, systemImage: "display").font(.headline)
                    }
                    let space = screen.colorSpace?.localizedName ?? "Unknown colour space"
                    Text("\(space) · \(Int(screen.frame.width)) × \(Int(screen.frame.height)) pt · up to \(screen.maximumFramesPerSecond) Hz")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("No display information available.")
                }
                Divider()
                switch adjustment.phase {
                case .preview:
                    HStack {
                        Button("Apply to display") {
                            session.stop()
                            adjustment.apply(preview, to: selectedID)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!adjustment.canApply || preview == .init())
                        Spacer(minLength: 4)
                        openDisplays
                    }
                    if adjustment.unavailable.isEmpty {
                        Text("Adjust the preview, then apply it to all apps on this display. Colours revert after \(SystemDisplayAdjustment.testSeconds) seconds unless you choose Keep.")
                            .foregroundStyle(.secondary)
                    } else {
                        Label(adjustment.unavailable, systemImage: "info.circle")
                    }
                case .testing(let remaining):
                    HStack {
                        Button("Keep") { adjustment.keep() }.buttonStyle(.borderedProminent)
                        Button("Restore") { adjustment.restore() }.keyboardShortcut(.cancelAction)
                        Spacer(minLength: 2)
                        Text("Reverts in \(remaining) s").monospacedDigit()
                    }
                    Text("Choose Keep to use these colours until you leave this tool. Your macOS profile stays unchanged.")
                        .foregroundStyle(.secondary)
                case .kept:
                    HStack {
                        Label("Active on display", systemImage: "checkmark.circle.fill").font(.headline)
                        Spacer()
                        Button("Restore") { adjustment.restore() }
                    }
                    Text("Restore to edit again. Leaving this tool also restores the original colours.")
                        .foregroundStyle(.secondary)
                case .restoreNeeded:
                    HStack {
                        Button("Retry restore") { adjustment.restore() }.buttonStyle(.borderedProminent)
                        Spacer()
                        openDisplays
                    }
                }
                if !adjustment.message.isEmpty {
                    Text(adjustment.message).font(.callout).textSelection(.enabled)
                }
                if settingsError { Text("Open System Settings → Displays to choose a colour profile.") }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(6)
        }
    }

    private var openDisplays: some View {
        Button("Open Displays…") {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") else { return }
            settingsError = !NSWorkspace.shared.open(url)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            displayControls
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Group {
                        HStack {
                            Text("Adjustments").font(.headline)
                            Spacer()
                            presets
                            Button("Reset") { apply(.init()) }
                                .disabled(preview == .init() && presetName.isEmpty)
                        }
                        control("Shadows", $preview.shadows)
                        control("Highlights", $preview.highlights)
                        control("Gamma", $preview.gamma, gamma: true)
                        control("Warmth", $preview.warmth)
                    }
                    .disabled(adjustment.active)
                    if !adjustment.active {
                        Divider()
                        ToneBoard(original: photo?.original, adjusted: adjusted, preview: preview, large: false)
                        photoControls
                    }
                    Divider()
                    if unreadablePresets {
                        HStack {
                            Text("The saved presets could not be read.")
                            Button("Clear saved presets…", role: .destructive) { confirmReset = true }
                                .confirmationDialog("Clear all unreadable presets?", isPresented: $confirmReset) {
                                    Button("Clear saved presets", role: .destructive) {
                                        storedPresets = Data()
                                        library = .init()
                                        unreadablePresets = false
                                    }
                                }
                        }
                    } else {
                        saveControls
                    }
                }.padding(6)
            }
        }
        .onAppear {
            refresh()
            do { library = try SystemToneLibrary(data: storedPresets) }
            catch { unreadablePresets = true }
        }
        .onDisappear {
            adjustment.restore()
            session.stop()
            imageTask?.cancel()
            imageTask = nil
        }
        .onChange(of: preview) {
            session.stop()
            presetStatus = ""
            renderPhoto()
        }
        .onChange(of: selected) {
            session.stop()
            adjustment.select(selectedID)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            session.stop()
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScreen.colorSpaceDidChangeNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in session.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            adjustment.restore()
            session.stop()
        }
    }

    private var presets: some View {
        Menu("Presets") {
            if !library.items.isEmpty {
                Section("Saved on this Mac") {
                    ForEach(library.items) { item in
                        Button(item.name) { apply(item.tone, name: item.name) }
                    }
                }
            }
            Section("Built in") {
                Button("Shadow detail") { apply(.init(shadows: 62, highlights: -24, gamma: 1.09, warmth: -8)) }
                Button("Warm") { apply(.init(shadows: 25, highlights: -35, gamma: 1.03, warmth: 38)) }
                Button("Soft highlights") { apply(.init(shadows: 10, highlights: -55, warmth: -6)) }
            }
        }.fixedSize()
    }

    private func apply(_ tone: SystemTonePreview, name: String = "") {
        preview = tone
        presetName = name
        presetStatus = ""
    }

    @ViewBuilder private var saveControls: some View {
        let current = library.find(presetName)
        HStack {
            TextField("Preset name", text: $presetName)
                .textFieldStyle(.roundedBorder)
                .onChange(of: presetName) { presetStatus = "" }
            Button(current == nil ? "Save preset" : "Update preset") {
                do {
                    var edited = library
                    try edited.save(preview, named: presetName)
                    storedPresets = try edited.encoded()
                    library = edited
                    presetStatus = "Saved in Presets."
                } catch { presetStatus = error.localizedDescription }
            }
            .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || current?.tone == preview)
            if let current {
                Button("Delete…", role: .destructive) { confirmDelete = true }
                    .confirmationDialog("Delete “\(current.name)”?", isPresented: $confirmDelete) {
                        Button("Delete preset", role: .destructive) {
                            do {
                                var edited = library
                                edited.remove(current)
                                storedPresets = try edited.encoded()
                                library = edited
                                presetName = ""
                            } catch { presetStatus = error.localizedDescription }
                        }
                    }
            }
        }
        if !presetStatus.isEmpty { Text(presetStatus).font(.callout).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var photoControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack { photoPicker; Spacer(); largePreview }
            VStack(alignment: .leading) { photoPicker; largePreview }
        }
        if !imageError.isEmpty { Text(imageError).font(.callout) }
    }

    private var photoPicker: some View {
        HStack {
            Button(photo == nil ? "Choose photo…" : "Change photo…", action: choosePhoto)
                .disabled(photo == nil && imageTask != nil)
            if photo != nil {
                Button("Remove") {
                    session.stop()
                    imageTask?.cancel()
                    imageTask = nil
                    photo = nil
                    adjusted = nil
                    imageError = ""
                }
            }
            if photo == nil && imageTask != nil { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder private var largePreview: some View {
        if session.remaining > 0 {
            Button("End preview · \(session.remaining) s") { session.stop() }
        } else {
            Button("Large preview · 10 s", action: showPreview)
                .disabled(!screens.indices.contains(selected) || imageTask != nil || (photo != nil && adjusted == nil))
        }
    }

    private func choosePhoto() {
        session.stop()
        Q.pickFile([.image]) { loadSelectedPhoto($0) }
    }

    private func loadSelectedPhoto(_ url: URL) {
        imageTask?.cancel()
        imageError = ""
        photo = nil
        adjusted = nil
        imageTask = Task {
            do {
                let result = try await SystemPreviewPhoto.load(url)
                try Task.checkCancellation()
                photo = result
                imageTask = nil
                renderPhoto()
            } catch {
                if !Task.isCancelled { imageError = error.localizedDescription; imageTask = nil }
            }
        }
    }

    private func renderPhoto() {
        guard let photo else { return }
        renderer.request(preview)
        guard imageTask == nil else { return }
        imageError = ""
        imageTask = Task {
            do {
                try await renderer.render(photo) { adjusted = $0 }
                imageTask = nil
            } catch {
                if !Task.isCancelled {
                    adjusted = nil
                    imageError = error.localizedDescription
                    imageTask = nil
                }
            }
        }
    }

    private func showPreview() {
        guard screens.indices.contains(selected) else { return }
        let screen = screens[selected]
        let frame = screen.visibleFrame.insetBy(dx: 30, dy: 30)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        window.title = "QUANT · Colour preview · \(screen.localizedName)"
        window.contentView = NSHostingView(rootView: TimedToneBoard(session: session, original: photo?.original,
                                                                   adjusted: adjusted, preview: preview))
        window.setFrame(frame, display: false)
        window.delegate = session
        session.start {
            window.delegate = nil
            window.close()
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func refresh() {
        let previous = selectedID
        screens = NSScreen.screens
        selected = screens.firstIndex(where: { displayID($0) == previous }) ?? 0
        adjustment.select(selectedID)
    }

    private func control(_ name: String, _ value: Binding<Double>, gamma: Bool = false) -> some View {
        HStack {
            Text(name).frame(width: 76, alignment: .leading)
            QStepSlider(name, value: value, in: gamma ? 0.6...1.8 : -100...100, step: gamma ? 0.01 : 1)
                .frame(maxWidth: .infinity, minHeight: 22)
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(gamma ? 2 : 0))))
                .monospacedDigit().frame(width: 40, alignment: .trailing)
        }
    }
}

private struct TimedToneBoard: View {
    @ObservedObject var session: SystemPreviewSession
    let original, adjusted: CGImage?
    let preview: SystemTonePreview

    var body: some View {
        VStack(spacing: 20) {
            ToneBoard(original: original, adjusted: adjusted, preview: preview, large: true)
            HStack {
                Text("Preview only · Closes in \(session.remaining) s").monospacedDigit()
                Button("End preview") { session.stop() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ToneBoard: View {
    let original, adjusted: CGImage?
    let preview: SystemTonePreview
    let large: Bool

    var body: some View {
        VStack(spacing: large ? 16 : 8) {
            if let original, let adjusted {
                HStack(spacing: 12) {
                    picture(original, name: "Reference")
                    picture(adjusted, name: "Preview")
                }
                .frame(maxHeight: large ? .infinity : 150)
            }
            strips("Reference", .init())
            strips("Preview", preview)
        }
    }

    private func picture(_ image: CGImage, name: String) -> some View {
        Image(image, scale: 1, label: Text(name))
            .resizable().scaledToFit()
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                Text(name).font(.caption).padding(5).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
            }
    }

    private func strips(_ name: String, _ curve: SystemTonePreview) -> some View {
        let levels: [Double] = [0, 0.02, 0.04, 0.08, 0.12, 0.18, 0.25, 0.35, 0.5, 0.65, 0.75, 0.82, 0.88, 0.92, 0.96, 0.98, 1]
        let colours: [(Double, Double, Double)] = [
            (0.82, 0.16, 0.2), (1, 0.55, 0.18), (0.99, 0.85, 0.26), (0.22, 0.72, 0.32),
            (0.1, 0.7, 0.74), (0.16, 0.36, 0.79), (0.46, 0.23, 0.68), (0.83, 0.24, 0.56)
        ]
        return HStack {
            Text(name).frame(width: 76, alignment: .leading)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(levels, id: \.self) { x in curve.colour((x, x, x)) }
                }
                HStack(spacing: 0) {
                    ForEach(colours.indices, id: \.self) { i in curve.colour(colours[i]) }
                }
            }
            .frame(height: large ? (original == nil ? 150 : 78) : 40)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
        }
    }
}

// MARK: - Auto clicker

struct SystemClickPlan {
    static let maxTargets = 6
    static let maxActions = 30
    static let intervals = [500, 1000, 2000]
    let order: [Int]
    let intervalMS: Int
    private let buttonCount: Int

    init(buttons: Int, cycles: Int, intervalMS: Int) throws {
        guard (1...Self.maxTargets).contains(buttons), (1...(Self.maxActions / buttons)).contains(cycles),
              Self.intervals.contains(intervalMS) else {
            throw QError("Choose up to six buttons and no more than 30 clicks per run.")
        }
        self.buttonCount = buttons
        self.intervalMS = intervalMS
        order = (0..<(buttons * cycles)).map { $0 % buttons }
    }

    @MainActor static func countdown(pause: (Int) async throws -> Void, update: (Int) -> Void) async throws {
        for seconds in (1...5).reversed() {
            try Task.checkCancellation()
            update(seconds)
            try await pause(1000)
        }
        try Task.checkCancellation()
    }

    @MainActor static func wait(
        milliseconds: Int, now: () -> ContinuousClock.Instant = { .now },
        sleep: (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) },
        validate: () throws -> Void
    ) async throws {
        let until = now().advanced(by: .milliseconds(milliseconds))
        while now() < until {
            try Task.checkCancellation()
            try await sleep(min(until, now().advanced(by: .milliseconds(80))))
            try validate()
        }
        guard now() < until.advanced(by: .seconds(1)) else {
            throw QError("Stopped after an unexpected delay.")
        }
    }

    /// The demo shares the same schedule, with no AX objects or press closure.
    @MainActor func forEachClick(pause: (Int) async throws -> Void,
                                 action: (Int, Int) async throws -> Void) async throws {
        for (step, index) in order.enumerated() {
            try Task.checkCancellation()
            if step > 0 { try await pause(intervalMS) }
            try Task.checkCancellation()
            try await action(step + 1, index)
            try Task.checkCancellation()
        }
    }

    /// Run an immutable snapshot. Re-read the exact control before each press,
    /// even when the previous press succeeded at this same point.
    @MainActor func execute<Element>(
        _ targets: [SystemClickTarget<Element>], pause: (Int) async throws -> Void,
        read: (CGPoint) async throws -> SystemClickTarget<Element>, validate: () throws -> Void,
        now: () -> ContinuousClock.Instant = { .now },
        update: (Int) -> Void, press: (SystemClickTarget<Element>) async throws -> Void
    ) async throws {
        guard targets.count == buttonCount, let first = targets.first,
              targets.allSatisfy({ $0.sameWindow(as: first) }) else {
            throw QError("The sequence must use buttons in one window.")
        }
        try await forEachClick(pause: pause) { step, index in
            try validate()
            let target = targets[index]
            let started = now()
            let current = try await read(target.point)
            try Task.checkCancellation()
            // A stalled Accessibility lookup must not trigger a late press
            // after the user has stopped waiting for the target to respond.
            guard started.duration(to: now()) < .seconds(1) else {
                throw QError("The target took too long to respond. Pick the button again.")
            }
            guard target.matches(current) else { throw QError("The button changed. Pick it again.") }
            update(step)
            try validate()
            try Task.checkCancellation()
            try await press(current)
        }
    }
}

/// Keep the exact AX objects as well as a point. A replaced control, a sheet or
/// a different app under the point must never receive the next action.
struct SystemClickTarget<Element: AnyObject>: Identifiable {
    let id = UUID()
    let point: CGPoint
    let windowNumber: Int
    let pid: pid_t
    let appName: String
    let label: String
    let window: Element
    let button: Element

    func sameWindow(as other: Self) -> Bool {
        pid == other.pid && windowNumber == other.windowNumber && CFEqual(window, other.window)
    }

    func matches(_ other: Self) -> Bool {
        sameWindow(as: other) && point == other.point && label == other.label && CFEqual(button, other.button)
    }
}

private typealias SequenceButton = SystemClickTarget<AXUIElement>

private extension SystemClickTarget where Element == AXUIElement {
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func isOrdinaryButton(_ button: AXUIElement) -> Bool {
        guard attribute(button, kAXRoleAttribute) as? String == kAXButtonRole else { return false }
        var subrole: CFTypeRef?
        // An ordinary push button has no subrole. A communication failure
        // must not be mistaken for an absent subrole on a window control.
        let result = AXUIElementCopyAttributeValue(button, kAXSubroleAttribute as CFString, &subrole)
        return result == .attributeUnsupported || result == .noValue
    }

    // AX IPC can wait for an unresponsive app. Keep it off the main actor and
    // use short, per-object timeouts without changing global AX settings.
    static func find(at point: CGPoint, screenHeight: CGFloat, windowNumber: Int,
                     pid: pid_t, appName: String) async throws -> Self {
        try Task.checkCancellation()
        let app = AXUIElementCreateApplication(pid)
        // An app-scoped hit test can return a button behind another app's
        // floating window. Only accept the owner of the actual topmost control.
        let desktop = AXUIElementCreateSystemWide()
        var picked: AXUIElement?
        var owner: pid_t = -1
        var actions: CFArray?
        guard AXUIElementSetMessagingTimeout(app, 0.2) == .success,
              AXUIElementCopyElementAtPosition(desktop, Float(point.x), Float(screenHeight - point.y), &picked) == .success,
              let button = picked, AXUIElementGetPid(button, &owner) == .success, owner == pid,
              AXUIElementSetMessagingTimeout(button, 0.2) == .success,
              isOrdinaryButton(button),
              attribute(button, kAXEnabledAttribute) as? Bool == true,
              AXUIElementCopyActionNames(button, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else {
            throw QError("Choose an enabled button that supports macOS Accessibility.")
        }

        try Task.checkCancellation()
        guard let raw = attribute(button, kAXWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID(),
              let top = attribute(button, kAXTopLevelUIElementAttribute), CFEqual(top, raw),
              let focused = attribute(app, kAXFocusedWindowAttribute), CFEqual(focused, raw) else {
            throw QError("The button must be in the active window. Sheets and dialogs are unavailable.")
        }
        let window = raw as! AXUIElement // Checked against AXUIElementGetTypeID above.
        guard AXUIElementSetMessagingTimeout(window, 0.2) == .success,
              attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attribute(window, kAXModalAttribute) as? Bool == false else {
            throw QError("Choose a button in a standard application window.")
        }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { attribute(button, $0) as? String }
        guard let label = names.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw QError("Choose a button with an accessible label so you can review it first.")
        }
        return Self(point: point, windowNumber: windowNumber, pid: pid, appName: appName,
                    label: label, window: window, button: button)
    }

    func press() async throws {
        try Task.checkCancellation()
        // AXPress addresses only the reviewed button. Never fall back to a
        // synthetic mouse click or retry an action with an ambiguous result.
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
            throw QError("The button did not confirm the action. Check the target app before trying again.")
        }
    }
}

struct ClickSettings {
    var cycles = 3
    var intervalMS = 1000

    static func maxCycles(buttons: Int) -> Int { SystemClickPlan.maxActions / max(1, buttons) }

    mutating func limit(to buttons: Int) {
        cycles = min(cycles, Self.maxCycles(buttons: buttons))
    }

    func plan(buttons: Int) throws -> SystemClickPlan {
        try SystemClickPlan(buttons: buttons, cycles: cycles, intervalMS: intervalMS)
    }

    var interval: String { "\((Double(intervalMS) / 1000).formatted()) s" }

    func summary(buttons: Int) -> String {
        let count = buttons * cycles
        let clicks = count == 1 ? "1 click" : "\(count) clicks"
        return buttons > 1 ? "\(buttons) × \(cycles) = \(clicks)" : clicks
    }
}

enum ClickAppPolicy {
    static func allows(bundle: String?, pid: pid_t, current: pid_t, regular: Bool) -> Bool {
        guard regular, pid > 0, pid != current, let id = bundle?.lowercased(), !id.isEmpty else { return false }
        return !["com.apple.systempreferences", "com.apple.systemsettings", "com.apple.securityagent",
                 "com.apple.loginwindow", "com.apple.passwords", "com.apple.keychainaccess"].contains(id)
    }

    static func allows(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && allows(bundle: app.bundleIdentifier, pid: app.processIdentifier,
                                    current: ProcessInfo.processInfo.processIdentifier,
                                    regular: app.activationPolicy == .regular)
    }

    /// Activation is asynchronous. Give the app time to come forward before
    /// showing the five-second timer. Never follow a switch to an unrelated app.
    @MainActor static func waitForFocus<App: Equatable>(
        target: App, own: App, frontmost: () -> App?, active: () -> Bool, pause: (Int) async throws -> Void
    ) async throws {
        for attempt in 0...25 {
            try Task.checkCancellation()
            let front = frontmost()
            guard front == nil || front == own || front == target else { throw CancellationError() }
            if front == target, active() { return }
            if attempt < 25 { try await pause(80) }
        }
        throw QError("Couldn’t bring the app forward. Open its window and try again.")
    }
}

@MainActor
private final class ButtonSequence: ObservableObject {
    @Published private(set) var buttons: [SequenceButton] = []
    @Published private(set) var apps: [NSRunningApplication] = []
    @Published var settings = ClickSettings()
    @Published var demoSettings = ClickSettings()
    @Published private(set) var demoCount = 0
    @Published private(set) var status = ""
    @Published private(set) var detail = ""
    @Published var trusted = false
    @Published private(set) var reviewing = false
    @Published private var task: Task<Void, Never>?
    @Published private(set) var target: NSRunningApplication?
    private var panel: NSPanel?
    private var deadline = ContinuousClock.now
    private var watchingFocus = false
    var busy: Bool { task != nil }
    var canAdd: Bool { buttons.count < SystemClickPlan.maxTargets }
    var appName: String { target?.localizedName ?? target?.bundleIdentifier ?? "App" }

    var access: QInputAccess { .buttons(bundleID: target?.bundleIdentifier) }

    func checkAccess() {
        apps = NSWorkspace.shared.runningApplications.filter(ClickAppPolicy.allows).sorted {
            ($0.localizedName ?? "").localizedStandardCompare($1.localizedName ?? "") == .orderedAscending
        }
        if target?.isTerminated == true {
            if panel != nil { stop() }
            buttons = []
            target = nil
            if !busy { status = "The selected app quit. Choose it again." }
        }
        trusted = target != nil && access.granted
        if !trusted, panel != nil { stop() }
    }

    func changeMode() {
        guard !busy else { return }
        finish("")
        demoCount = 0
    }

    func remove(_ button: SequenceButton) {
        guard !busy else { return }
        buttons.removeAll { $0.id == button.id }
        if buttons.isEmpty { clear() } else { finish("") }
    }

    func clear() {
        guard !busy else { return }
        buttons = []
        target = nil
        trusted = false
        finish("")
    }

    func stop() {
        guard busy || panel != nil else { return }
        task?.cancel()
        finish(busy ? "Stopped." : "")
    }

    func activeAppChanged() {
        guard watchingFocus, NSWorkspace.shared.frontmostApplication != target else { return }
        if busy { stop() } else { finish(status) }
    }

    private func finish(_ message: String) {
        watchingFocus = false
        reviewing = false
        panel?.close()
        panel = nil
        task = nil
        status = message
        detail = ""
    }

    func edit() {
        guard !busy else { return }
        finish(status)
        NSApp.activate()
    }

    func startDemo() {
        guard !busy, panel == nil else { return }
        demoCount = 0
        status = "Demo running"
        task = Task {
            do {
                let plan = try demoSettings.plan(buttons: 1)
                try await plan.forEachClick(pause: { ms in
                    try await SystemClickPlan.wait(milliseconds: ms, validate: {
                        if NSEvent.modifierFlags.contains(.control) { throw CancellationError() }
                    })
                }) { step, _ in
                    demoCount = step
                }
                finish("Demo complete")
            } catch {
                if !Task.isCancelled { finish(error is CancellationError ? "Stopped." : error.localizedDescription) }
            }
        }
    }

    private func showStopPanel() throws {
        guard let screen = NSScreen.main else { throw QError("No screen available for the Stop control.") }
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 356, height: 118),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "QUANT Auto clicker"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isMovableByWindowBackground = true
        let host = ClickPanelHost(rootView: ClickPanel(sequence: self))
        host.sizingOptions = []
        window.contentView = host
        let available = screen.visibleFrame.insetBy(dx: 14, dy: 14)
        let size = window.frame.size
        for y in [available.maxY - size.height, available.minY, available.midY - size.height / 2] {
            for x in [available.maxX - size.width, available.minX] {
                let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
                if available.contains(frame) && !buttons.contains(where: { frame.contains($0.point) }) {
                    window.setFrameOrigin(frame.origin)
                    window.orderFrontRegardless()
                    panel = window
                    return
                }
            }
        }
        throw QError("Leave a corner of the screen free for the Stop control.")
    }

    private func validateRun() throws {
        try Task.checkCancellation()
        guard !NSEvent.modifierFlags.contains(.control) else { throw CancellationError() }
        guard ContinuousClock.now < deadline, let panel, panel.isVisible,
              panel.occlusionState.contains(.visible), !NSApp.isHidden else {
            throw QError("Stopped because the time limit expired or the Stop control was hidden.")
        }
        if watchingFocus {
            guard let target, target.isActive, NSWorkspace.shared.frontmostApplication == target else {
                throw QError("Stopped because the active app changed.")
            }
        }
    }

    private func pause(milliseconds: Int) async throws {
        try await SystemClickPlan.wait(milliseconds: milliseconds, validate: validateRun)
    }

    private func readButton(at point: CGPoint) async throws -> SequenceButton {
        try validateRun()
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        guard access.granted, let height = NSScreen.screens.first?.frame.maxY,
              let app = target, ClickAppPolicy.allows(app), app.isActive, number > 0 else {
            throw QError("Check Accessibility and keep the selected app in front.")
        }
        if let first = buttons.first, first.pid != app.processIdentifier || first.windowNumber != number {
            throw QError("Keep the original window in front. Clear the list to choose a different window.")
        }
        let picked = try await SequenceButton.find(at: point, screenHeight: height, windowNumber: number,
                                                   pid: app.processIdentifier, appName: appName)
        try validateRun()
        guard app.isActive, NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == number,
              buttons.first.map({ $0.sameWindow(as: picked) }) ?? true else {
            throw QError("The target window changed. Pick the button again.")
        }
        return picked
    }

    func select(_ app: NSRunningApplication) {
        guard !busy, buttons.isEmpty, ClickAppPolicy.allows(app) else { return }
        target = app
        trusted = access.granted
        finish("")
    }

    func begin(picking: Bool) {
        guard !busy, picking ? canAdd : !buttons.isEmpty else { return }
        checkAccess()
        guard trusted, let app = target, ClickAppPolicy.allows(app) else {
            finish("Choose an open app with Accessibility enabled.")
            return
        }
        finish("Preparing \(appName)…")
        do {
            try showStopPanel()
        } catch {
            finish(error.localizedDescription)
            return
        }
        deadline = .now.advanced(by: .seconds(75))
        task = Task {
            do {
                try Task.checkCancellation()
                if !app.isActive {
                    guard NSApp.isActive else { throw CancellationError() }
                    NSApp.yieldActivation(to: app)
                    guard app.activate(from: .current, options: []) else {
                        throw QError("Couldn’t bring the app forward. Open its window and try again.")
                    }
                }
                try await ClickAppPolicy.waitForFocus(target: app, own: .current,
                    frontmost: { NSWorkspace.shared.frontmostApplication }, active: { app.isActive }, pause: pause)
                watchingFocus = true
                try await SystemClickPlan.countdown(pause: pause) { seconds in
                    status = picking ? "Hover over a button · \(seconds) s" : "Starting in \(seconds) s"
                    detail = picking ? "Keep the pointer still. No click needed." : settings.summary(buttons: buttons.count)
                }
                if picking {
                    status = "Checking button…"
                    let picked = try await readButton(at: NSEvent.mouseLocation)
                    try Task.checkCancellation()
                    buttons.append(picked)
                    settings.limit(to: buttons.count)
                    review()
                } else {
                    let plan = try settings.plan(buttons: buttons.count)
                    try await plan.execute(buttons, pause: pause, read: readButton, validate: validateRun) { step in
                        status = "Click \(step) of \(plan.order.count)"
                        detail = buttons[plan.order[step - 1]].label
                    } press: { current in
                        guard access.granted else { throw QError("Accessibility access was lost.") }
                        try validateRun()
                        try await current.press()
                    }
                    finish("Completed \(plan.order.count) click\(plan.order.count == 1 ? "" : "s").")
                }
            } catch {
                // A manual stop already dismissed the panel. Never touch a newer run.
                if !Task.isCancelled {
                    if error is CancellationError { finish("Stopped.") }
                    else if watchingFocus, app.isActive { review(error: error.localizedDescription) }
                    else { finish(error.localizedDescription) }
                }
            }
        }
    }

    private func review(error: String = "") {
        status = error
        task = nil
        reviewing = true
        let height = error.isEmpty ? 122 + 24 * buttons.count : 148
        if let panel {
            let origin = panel.frame
            panel.setContentSize(NSSize(width: 356, height: height))
            let frame = NSRect(x: origin.minX, y: origin.maxY - panel.frame.height,
                               width: panel.frame.width, height: panel.frame.height)
            panel.setFrame(panel.constrainFrameRect(frame, to: panel.screen), display: true)
        }
    }
}

private final class ClickPanelHost: NSHostingView<ClickPanel> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Stay in the selected app while reviewing the labels. Capturing a button
/// never schedules a press. Start is a separate action with its own countdown.
private struct ClickPanel: View {
    @ObservedObject var sequence: ButtonSequence

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(sequence.appName).font(.headline).lineLimit(1)
                Spacer()
                if !sequence.reviewing {
                    Button("Stop", role: .destructive, action: sequence.stop)
                        .buttonStyle(.borderedProminent).tint(.red)
                } else {
                    Button("Done", action: sequence.stop)
                }
            }
            if !sequence.reviewing {
                Text(sequence.status).font(.title3.bold()).monospacedDigit().lineLimit(1)
                Text(sequence.detail).lineLimit(1)
                Text("Hold Control to stop.").font(.caption).foregroundStyle(.secondary)
            } else if !sequence.status.isEmpty {
                Text(sequence.status).fixedSize(horizontal: false, vertical: true)
                Button("Back to QUANT", action: sequence.edit)
            } else {
                ForEach(Array(sequence.buttons.enumerated()), id: \.element.id) { index, button in
                    Text("\(index + 1).  \(button.label)").lineLimit(1).help(button.label)
                }
                Text("\(sequence.settings.summary(buttons: sequence.buttons.count)) · \(sequence.settings.interval) between clicks")
                    .foregroundStyle(.secondary).font(.callout)
                HStack {
                    Button("Edit in QUANT", action: sequence.edit)
                    if sequence.canAdd {
                        Button("Add button") { sequence.begin(picking: true) }
                    }
                    Spacer()
                    Button("Start") { sequence.begin(picking: false) }
                        .buttonStyle(.borderedProminent)
                        .disabled(sequence.buttons.isEmpty)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct ClickTiming: View {
    @Binding var settings: ClickSettings
    let buttons: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(buttons == 1 ? "Clicks" : "Rounds")
                Spacer()
                Text("\(settings.cycles)").monospacedDigit().bold()
                Stepper(buttons == 1 ? "Clicks" : "Rounds", value: $settings.cycles,
                        in: 1...ClickSettings.maxCycles(buttons: buttons)).labelsHidden()
            }
            HStack {
                Text("Interval")
                Spacer()
                Picker("Interval between clicks", selection: $settings.intervalMS) {
                    ForEach(SystemClickPlan.intervals, id: \.self) { ms in
                        Text("\((Double(ms) / 1000).formatted()) s").tag(ms)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 188)
            }
            if buttons > 1 {
                Text("\(settings.summary(buttons: buttons)) in list order").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct ButtonSequenceView: View {
    @StateObject private var sequence = ButtonSequence()
    @State private var demo = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Mode", selection: $demo) {
                Text("App buttons").tag(false)
                Text("Try a demo").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 320)
            .disabled(sequence.busy)
            .onChange(of: demo) { _, _ in sequence.changeMode() }

            if demo {
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("Practice counter", systemImage: "hand.tap").font(.headline)
                            Spacer()
                            Text("\(sequence.demoCount)").font(.title.bold()).monospacedDigit()
                        }
                        Text("Watch this counter go up at your chosen speed. No permissions or real clicks.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        ClickTiming(settings: $sequence.demoSettings, buttons: 1).disabled(sequence.busy)
                        HStack {
                            if sequence.busy { stop }
                            else { Button("Run demo", action: sequence.startDemo).buttonStyle(.borderedProminent) }
                            Text(sequence.status).font(.callout)
                        }
                    }.padding(8)
                }
            } else {
                targets
                if sequence.trusted {
                    controls
                } else if let app = sequence.target {
                    QAccessibilitySetup(granted: $sequence.trusted, access: sequence.access)
                        .id(app)
                }
                if !sequence.busy, !sequence.status.isEmpty {
                    Text(sequence.status).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { sequence.checkAccess() }
        .onDisappear { sequence.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in sequence.checkAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in sequence.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in sequence.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in sequence.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in sequence.activeAppChanged() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in sequence.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in sequence.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in sequence.stop() }
    }

    @ViewBuilder private var controls: some View {
        GroupBox {
            ClickTiming(settings: $sequence.settings, buttons: max(1, sequence.buttons.count))
                .padding(8)
        }
        .disabled(sequence.busy)
        if sequence.busy {
            HStack { stop; Text(sequence.status).monospacedDigit() }
        } else if !sequence.buttons.isEmpty {
            let count = sequence.buttons.count * sequence.settings.cycles
            Button(count == 1 ? "Start · 1 click" : "Start · \(count) clicks") { sequence.begin(picking: false) }
                .buttonStyle(.borderedProminent)
        }
        Text("Start gives you 5 seconds to cancel. Hold Control or use Stop at any time. Only repeat actions you know are safe.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var stop: some View {
        Button("Stop", role: .destructive, action: sequence.stop)
            .buttonStyle(.borderedProminent).tint(.red)
    }

    private var targets: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                if sequence.buttons.isEmpty {
                    Text("Target app").font(.headline)
                    HStack {
                        Menu {
                            ForEach(sequence.apps, id: \.self) { app in
                                Button(app.localizedName ?? app.bundleIdentifier ?? "App") { sequence.select(app) }
                            }
                        } label: {
                            Text(sequence.target == nil ? "Choose an open app…" : sequence.appName).lineLimit(1)
                        }
                        .frame(maxWidth: 250).disabled(sequence.apps.isEmpty)
                        Button { sequence.checkAccess() } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Refresh apps").help("Refresh apps")
                        Spacer()
                    }
                    if sequence.apps.isEmpty {
                        Text("Open an app with a standard window, then refresh.").foregroundStyle(.secondary)
                    } else if sequence.target == nil {
                        Text("Choose an app to check Accessibility access. You’ll pick a button and review it before any clicks.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if sequence.trusted {
                        Text("The app will come forward. You have 5 seconds to point at a button without clicking. Review it before starting.")
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Pick button") { sequence.begin(picking: true) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    HStack {
                        Text(sequence.appName).font(.headline).lineLimit(1)
                        Spacer()
                        Button("Clear", action: sequence.clear)
                    }
                    ForEach(Array(sequence.buttons.enumerated()), id: \.element.id) { index, button in
                        HStack {
                            Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                            Text(button.label).lineLimit(2).help(button.label)
                            Spacer()
                            Button { sequence.remove(button) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).accessibilityLabel("Remove \(button.label)")
                        }
                    }
                    if sequence.canAdd, sequence.trusted {
                        Button("Add another button") { sequence.begin(picking: true) }
                    }
                    Text("Up to six buttons in one window. Keep them in place.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        }
        .disabled(sequence.busy)
    }
}
