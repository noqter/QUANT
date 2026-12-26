import AppKit
import CoreAudio
import SwiftUI
import Synchronization

// The controls and sample processing can be exercised without opening an audio device.
struct MixerLevels: Equatable {
    var percent = 100.0
    var muted = false
    var boost = false {
        didSet { if !boost { percent = min(percent, 100) } }
    }

    var target: Int {
        guard !muted, percent.isFinite else { return 0 }
        return Int(min(boost ? 200 : 100, max(0, percent)).rounded())
    }
}

struct MixerStereo {
    // Float32 accumulation can leave a residual sample at mute or stall the
    // limiter just below unity, especially at high sample rates.
    private var gain = 0.0
    private var limiter = 1.0
    private let slew: Double
    private let release: Double

    init(sampleRate: Double) {
        slew = 1 / (0.025 * sampleRate)
        release = 1 / (0.080 * sampleRate)
    }

    static func supports(_ format: AudioStreamBasicDescription) -> Bool {
        let flags = format.mFormatFlags
        return format.mFormatID == kAudioFormatLinearPCM &&
            flags & kAudioFormatFlagIsFloat != 0 &&
            flags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved |
                     kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsNonMixable) == 0 &&
            format.mBitsPerChannel == 32 && format.mChannelsPerFrame == 2 &&
            format.mBytesPerFrame == 8 && format.mBytesPerPacket == 8 && format.mFramesPerPacket == 1 &&
            (8_000...384_000).contains(format.mSampleRate)
    }

    // Only the HAL IOProc touches this state. No locks, allocations or calls back to the UI.
    // The linked limiter preserves stereo balance and recovers gradually after a transient.
    mutating func process(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>,
                          frames: Int, percent: Int) -> Bool {
        let target = Double(max(0, min(percent, 200))) / 100
        var audible = false
        for frame in 0..<frames {
            let i = frame * 2
            let l = input[i], r = input[i + 1]
            let left = l.isFinite && abs(l) <= 16 ? l : 0
            let right = r.isFinite && abs(r) <= 16 ? r : 0
            let peak = max(abs(left), abs(right))
            if peak > 0.000001 { audible = true }
            let distance = target - gain
            gain = abs(distance) <= slew + 1e-10 ? target : gain + (distance > 0 ? slew : -slew)
            let amplitude = Double(peak) * gain
            let ceiling = amplitude > 1 ? 1 / amplitude : 1
            let released = limiter + (1 - limiter) * release
            limiter = min(ceiling, 1 - released < 1e-8 ? 1 : released)
            let scale = Float(gain * limiter)
            output[i] = min(1, max(-1, left * scale))
            output[i + 1] = min(1, max(-1, right * scale))
        }
        return audible
    }
}

final class MixerSignal: Sendable, PropertyListenerDelegate {
    let percent = Atomic<Int>(100)
    let invalid = Atomic<Bool>(false)
    let received = Atomic<Bool>(false)
    let heard = Atomic<Bool>(false)

    func propertiesChanged(properties: [AudioObjectPropertyAddress]) {
        invalid.store(true, ordering: .relaxed)
    }
}

final class MixerRenderer {
    private var stereo: MixerStereo
    private let signal: MixerSignal

    init(rate: Double, signal: MixerSignal) {
        stereo = MixerStereo(sampleRate: rate)
        self.signal = signal
    }

    func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        // Core Audio zeroes the output buffers before invoking the callback.
        guard !signal.invalid.load(ordering: .relaxed) else { return }
        guard input.pointee.mNumberBuffers == 1, output.pointee.mNumberBuffers == 1,
              input.pointee.mBuffers.mNumberChannels == 2, output.pointee.mBuffers.mNumberChannels == 2,
              input.pointee.mBuffers.mDataByteSize == output.pointee.mBuffers.mDataByteSize,
              input.pointee.mBuffers.mDataByteSize.isMultiple(of: 8) else {
            signal.invalid.store(true, ordering: .relaxed)
            return
        }
        let frames = Int(input.pointee.mBuffers.mDataByteSize) / 8
        // A zero-frame callback cannot establish that the route is working.
        guard frames > 0 else { return }
        guard let src = input.pointee.mBuffers.mData, let dst = output.pointee.mBuffers.mData,
              Int(bitPattern: src).isMultiple(of: MemoryLayout<Float>.alignment),
              Int(bitPattern: dst).isMultiple(of: MemoryLayout<Float>.alignment) else {
            signal.invalid.store(true, ordering: .relaxed)
            return
        }
        let audible = stereo.process(src.assumingMemoryBound(to: Float.self),
                                     dst.assumingMemoryBound(to: Float.self),
                                     frames: frames, percent: signal.percent.load(ordering: .relaxed))
        if audible { signal.heard.store(true, ordering: .relaxed) }
        signal.received.store(true, ordering: .relaxed)
    }
}

struct MixerStream {
    let id: AudioObjectID
    let direction: AudioHardwareDirection
    let format: AudioStreamBasicDescription
}

// A reconnected output can reuse its UID. Pin the device, stream and rate too,
// so a stale row cannot start a route after the permission dialog closes.
struct MixerOutput: Hashable {
    let device: AudioObjectID
    let stream: AudioObjectID
    let uid: String
    let rate: Double

    init(device: AudioObjectID, uid: String, transport: UInt32, streams: [MixerStream], hasInput: Bool) throws {
        // Never add a microphone or a virtual loopback device to a private aggregate.
        guard device != kAudioObjectUnknown, !uid.isEmpty, !hasInput,
              ![kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate,
                kAudioDeviceTransportTypeVirtual].contains(transport),
              streams.count == 1, let stream = streams.first, stream.id != kAudioObjectUnknown,
              stream.direction == .output, MixerStereo.supports(stream.format) else {
            throw QError("Select an output-only stereo device such as Mac speakers. Combined input/output devices, virtual devices and surround outputs are unsupported.")
        }
        self.device = device
        self.stream = stream.id
        self.uid = uid
        rate = stream.format.mSampleRate
    }
}

struct MixerKey: Hashable {
    let object: AudioObjectID
    let pid: pid_t
    let output: MixerOutput

    init?(object: AudioObjectID, pid: pid_t, output: MixerOutput) {
        guard object != kAudioObjectUnknown, pid > 0, pid != getpid() else { return nil }
        self.object = object
        self.pid = pid
        self.output = output
    }

    func usesOutput(in data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            let size = MemoryLayout<AudioObjectID>.size
            guard bytes.count.isMultiple(of: size) else { return false }
            return stride(from: 0, to: bytes.count, by: size).contains { offset in
                bytes.loadUnaligned(fromByteOffset: offset, as: AudioObjectID.self) == output.device
            }
        }
    }
}

struct MixerSource: Identifiable {
    let id: MixerKey
    let name: String
    let playing: Bool
    var signal: MixerSignal?
    var awaitingSignal = false
}

struct MixerSnapshot {
    var output = ""
    var sources: [MixerSource] = []
    var notice: String?
}

// Keep hardware calls behind one boundary. Every successful acquisition supplies
// its own release operation before the caller attempts any fallible property reads.
struct MixerObject<Value> {
    let id: AudioObjectID
    let read: () throws -> Value
    let destroy: () -> Void
}

typealias MixerTap = MixerObject<(description: CATapDescription, uid: String, format: AudioStreamBasicDescription)>
typealias MixerAggregate = MixerObject<[MixerStream]>

struct MixerIO {
    let start: () throws -> Void
    let stop: () -> Void
    let destroy: () -> Void
}

protocol MixerHardware: Sendable {
    func scan(keeping: Set<MixerKey>) throws -> MixerSnapshot
    func validate(_ key: MixerKey) throws
    func makeTap(_ description: CATapDescription) throws -> MixerTap
    func makeAggregate(_ configuration: [String: Any]) throws -> MixerAggregate
    func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
               queue: DispatchQueue, signal: MixerSignal) throws -> () -> Void
    func register(_ device: AudioObjectID, callback: @escaping AudioDeviceIOBlock) throws -> MixerIO
}

private struct MixerCoreAudio: MixerHardware {
    private func streams(_ device: AudioHardwareDevice) throws -> [MixerStream] {
        try device.streams.map { try MixerStream(id: $0.id, direction: $0.direction, format: $0.virtualFormat) }
    }

    private func currentOutput() throws -> (device: MixerOutput, name: String) {
        guard let output = try AudioHardwareSystem.shared.defaultOutputDevice, try output.isAlive else {
            throw QError("Choose a sound output in System Settings.")
        }
        let device = try MixerOutput(device: output.id, uid: output.uid, transport: output.transportType,
                                     streams: streams(output),
                                     hasInput: output.inputStreamConfiguration.contains { $0.mNumberChannels > 0 })
        return (device, try output.name)
    }

    private func status(_ process: AudioHardwareProcess, on output: MixerOutput) -> (key: MixerKey, playing: Bool)? {
        guard let pid = try? process.pid, let key = MixerKey(object: process.id, pid: pid, output: output),
              let playing = try? process.isRunningOutput else { return nil }
        if playing {
            let address = PropertyAddress(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            guard let data = try? process.propertyData(address: address), key.usesOutput(in: data) else { return nil }
        }
        return (key, playing)
    }

    func scan(keeping: Set<MixerKey>) throws -> MixerSnapshot {
        let output = try currentOutput()
        var result = MixerSnapshot(output: output.name)
        for process in try AudioHardwareSystem.shared.processes {
            guard let (key, playing) = status(process, on: output.device),
                  playing || keeping.contains(key) else { continue }
            let app = NSRunningApplication(processIdentifier: key.pid)
            let name = app?.localizedName ?? (try? process.bundleID) ?? "Audio process"
            result.sources.append(MixerSource(id: key, name: name, playing: playing))
        }
        return result
    }

    func validate(_ key: MixerKey) throws {
        let output = try currentOutput()
        guard let process = try AudioHardwareSystem.shared.process(for: key.pid),
              let current = status(process, on: output.device), current.key == key, current.playing else {
            throw QError("Playback changed. Start the app’s audio and choose Mix again.")
        }
    }

    func makeTap(_ description: CATapDescription) throws -> MixerTap {
        guard let tap = try AudioHardwareSystem.shared.makeProcessTap(description: description) else {
            throw QError("Could not access this app’s audio. Check system audio recording permission for QUANT.")
        }
        return MixerTap(id: tap.id, read: { try (tap.description, tap.uid, tap.format) },
                        destroy: { AudioHardwareDestroyProcessTap(tap.id) })
    }

    func makeAggregate(_ configuration: [String: Any]) throws -> MixerAggregate {
        guard let device = try AudioHardwareSystem.shared.makeAggregateDevice(description: configuration) else {
            throw QError("Could not create the temporary audio route.")
        }
        return MixerAggregate(id: device.id, read: { try streams(device) },
                              destroy: { AudioHardwareDestroyAggregateDevice(device.id) })
    }

    func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
               queue: DispatchQueue, signal: MixerSignal) throws -> () -> Void {
        // Dedicated observers avoid modifying the delegates of any shared hardware object.
        let observer = AudioHardwareObject(id: object)
        let address = PropertyAddress(selector)
        observer.delegates = [signal]
        try observer.addListener(forProperties: [address], dispatchQueue: queue)
        return {
            try? observer.removeListener(forProperties: [address], dispatchQueue: queue)
            observer.delegates = []
        }
    }

    func register(_ device: AudioObjectID, callback: @escaping AudioDeviceIOBlock) throws -> MixerIO {
        var handle: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&handle, device, nil, callback)
        guard status == noErr, let proc = handle else { throw AudioHardwareError(status) }
        return MixerIO(start: {
            let result = AudioDeviceStart(device, proc)
            guard result == noErr else { throw AudioHardwareError(result) }
        }, stop: { AudioDeviceStop(device, proc) }, destroy: { AudioDeviceDestroyIOProcID(device, proc) })
    }
}

// One private, output-specific tap per selected process. The system’s device selection,
// volume and mute settings are never written. All creation and teardown run on MixerEngine.
private final class MixerRoute {
    let signal = MixerSignal()
    private var cleanup: [() -> Void] = []
    private let queue = DispatchQueue(label: "QUANT.Mixer.Route")
    private var lastCallback = ContinuousClock.now
    private var lastSignal = ContinuousClock.now

    func start(_ key: MixerKey, on hardware: any MixerHardware) throws {
        func validate() throws {
            try Task.checkCancellation()
            try hardware.validate(key)
            try Task.checkCancellation()
            guard !signal.invalid.load(ordering: .relaxed) else {
                throw QError("The output changed during setup.")
            }
        }
        func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws {
            cleanup.append(try hardware.watch(object, selector, queue: queue, signal: signal))
        }

        let output = key.output
        try validate()
        let description = CATapDescription(processes: [key.object], deviceUID: output.uid, stream: 0)
        description.name = "QUANT App mixer"
        description.isExclusive = false
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        #if compiler(>=6.2)
        if #available(macOS 26, *) { description.isProcessRestoreEnabled = false }
        #endif
        let tap = try hardware.makeTap(description)
        cleanup.append(tap.destroy)
        // Permission dialogs can outlive either the selected app or this panel.
        try validate()
        let details = try tap.read()
        let actual = details.description
        guard actual.isPrivate, !actual.isExclusive, actual.processes == [key.object],
              actual.deviceUID == output.uid, actual.stream == 0, actual.muteBehavior == .mutedWhenTapped,
              MixerStereo.supports(details.format), details.format.mSampleRate == output.rate else {
            throw QError("This app’s playback format cannot be mixed on the selected output.")
        }
        let configuration: [String: Any] = [
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceNameKey: "QUANT App mixer",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: output.uid,
                                                     kAudioSubDeviceInputChannelsKey: 0]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: details.uid,
                                               kAudioSubTapDriftCompensationKey: true]]
        ]
        let device = try hardware.makeAggregate(configuration)
        cleanup.append(device.destroy)
        let streams = try device.read()
        guard streams.count == 2, streams.filter({ $0.direction == .input }).count == 1 else {
            throw QError("The output does not provide a separate stereo path for this app.")
        }
        try watch(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        try watch(output.device, kAudioDevicePropertyDeviceIsAlive)
        try watch(tap.id, kAudioTapPropertyFormat)
        try watch(output.stream, kAudioStreamPropertyVirtualFormat)
        for stream in streams {
            try watch(stream.id, kAudioStreamPropertyVirtualFormat)
            guard MixerStereo.supports(stream.format), stream.format.mSampleRate == output.rate else {
                throw QError("The app and output must use the same stereo format.")
            }
        }
        let renderer = MixerRenderer(rate: output.rate, signal: signal)
        let io = try hardware.register(device.id) { _, input, _, output, _ in
            renderer.render(input, output)
        }
        cleanup.append(io.destroy)
        try validate()
        cleanup.append(io.stop)
        try io.start()
        // The driver can report a route change from inside AudioDeviceStart.
        // Release the now-muted tap immediately instead of waiting for a scan.
        try validate()
        lastCallback = .now
        lastSignal = lastCallback
    }

    func isHealthy(playing: Bool, at now: ContinuousClock.Instant) -> Bool {
        if signal.received.exchange(false, ordering: .relaxed) || !playing { lastCallback = now }
        // A running callback may return only silence after a once-audible stream
        // stalls. Reset the grace period during an intentional playback pause.
        if signal.heard.exchange(false, ordering: .relaxed) || !playing { lastSignal = now }
        return !signal.invalid.load(ordering: .relaxed) && lastCallback.duration(to: now) < .seconds(3)
    }

    func awaitingSignal(at now: ContinuousClock.Instant) -> Bool {
        lastSignal.duration(to: now) >= .seconds(2)
    }

    func close() {
        // Disarm queued callbacks before stopping IO. Stopping the read releases
        // .mutedWhenTapped and restores normal playback even on partial startup.
        signal.invalid.store(true, ordering: .relaxed)
        for release in cleanup.reversed() { release() }
        cleanup.removeAll()
    }

    deinit { close() }
}

actor MixerEngine {
    private let hardware: any MixerHardware
    private var routes: [MixerKey: MixerRoute] = [:]

    init(hardware: any MixerHardware = MixerCoreAudio()) { self.hardware = hardware }

    func start(_ key: MixerKey) throws {
        guard routes[key] == nil else { return }
        let route = MixerRoute()
        do {
            try route.start(key, on: hardware)
            try Task.checkCancellation()
            routes[key] = route
        } catch {
            route.close()
            throw error
        }
    }

    func stop(_ key: MixerKey) { routes.removeValue(forKey: key)?.close() }

    func stopAll() {
        for route in routes.values { route.close() }
        routes.removeAll()
    }

    func scan(at now: ContinuousClock.Instant = .now) throws -> MixerSnapshot {
        do {
            var result = try hardware.scan(keeping: Set(routes.keys))
            let present = Set(result.sources.map(\.id))
            for key in routes.keys where !present.contains(key) {
                stop(key)
                result.notice = "An app closed or the output changed. Its mix was removed."
            }
            for index in result.sources.indices {
                let key = result.sources[index].id
                guard let route = routes[key] else { continue }
                let playing = result.sources[index].playing
                guard route.isHealthy(playing: playing, at: now) else {
                    stop(key)
                    result.notice = "The audio path changed or stopped responding. Mixing stopped."
                    continue
                }
                result.sources[index].signal = route.signal
                result.sources[index].awaitingSignal = playing && route.awaitingSignal(at: now)
            }
            result.sources.removeAll { !$0.playing && $0.signal == nil }
            result.sources.sort { lhs, rhs in
                lhs.name == rhs.name ? lhs.id.pid < rhs.id.pid :
                    lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return result
        } catch {
            stopAll()
            throw error
        }
    }
}

private struct MixerControls: View {
    let signal: MixerSignal
    let app: String
    @State private var levels = MixerLevels()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    levels.muted.toggle()
                } label: {
                    Image(systemName: levels.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 20)
                }
                .help(levels.muted ? "Unmute \(app)" : "Mute \(app)")
                .accessibilityLabel(levels.muted ? "Unmute \(app)" : "Mute \(app)")
                Slider(value: $levels.percent, in: 0...(levels.boost ? 200 : 100), step: 1)
                    .accessibilityLabel("\(app) volume")
                    .accessibilityValue("\(Int(levels.percent)) percent")
                Text(levels.muted ? "Muted" : "\(Int(levels.percent))%")
                    .monospacedDigit().frame(minWidth: 48, alignment: .trailing)
                Button("Reset") { levels = MixerLevels() }
                    .disabled(levels == MixerLevels())
            }
            HStack {
                Toggle("Allow boost to 200%", isOn: $levels.boost)
                if levels.boost {
                    Text("Raise the level gradually. Loud peaks are limited.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: levels) { _, updated in
            signal.percent.store(updated.target, ordering: .relaxed)
        }
    }
}

struct MixerPanel: View {
    let id: String

    private enum Action: Equatable {
        case idle, scan, start(MixerKey), stop(MixerKey)
    }

    @State private var engine = MixerEngine()
    @State private var action: Action = .idle
    @State private var snapshot = MixerSnapshot()
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(snapshot.output.isEmpty ? "Default stereo output" : snapshot.output,
                              systemImage: "hifispeaker.2").font(.headline)
                        Spacer()
                        if action == .idle {
                            Button("Find playing apps") { notice = nil; action = .scan }
                                .buttonStyle(.borderedProminent)
                        } else {
                            Button("Stop all") { reset() }
                        }
                    }
                    Text("Play audio, then choose Mix for each app. macOS may ask to allow system audio recording. QUANT processes only the selected app’s output and saves no audio.")
                    Text("Stopping, switching outputs or leaving this tool restores the original volume, including for muted apps.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
            }
            if let notice {
                HStack(alignment: .top) {
                    Label(notice, systemImage: "info.circle").textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { self.notice = nil }
                }
            }
            if action != .idle {
                if snapshot.output.isEmpty {
                    ProgressView().controlSize(.small)
                } else if snapshot.sources.isEmpty {
                    Label("Waiting for an app to play through this output…", systemImage: "waveform")
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshot.sources) { source in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(source.name).font(.headline).lineLimit(1).help(source.name)
                                Text("PID \(String(source.id.pid))").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if !source.playing {
                                    Text("Paused").foregroundStyle(.secondary)
                                }
                                if action == .start(source.id) || action == .stop(source.id) {
                                    ProgressView().controlSize(.small)
                                } else if source.signal != nil {
                                    Button("Stop mixing") { action = .stop(source.id) }
                                        .disabled(action != .scan)
                                } else {
                                    Button("Mix") { notice = nil; action = .start(source.id) }
                                        .buttonStyle(.borderedProminent).disabled(action != .scan)
                                }
                            }
                            if let signal = source.signal {
                                MixerControls(signal: signal, app: source.name).id(ObjectIdentifier(signal))
                                if source.awaitingSignal {
                                    Text("No incoming audio for 2 seconds. If you expect sound, check playback and QUANT’s system audio recording permission.")
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                    }
                }
            }
        }
        .task(id: action) { await perform(action) }
        .onDisappear { reset() }
    }

    private func reset() {
        for source in snapshot.sources { source.signal?.invalid.store(true, ordering: .relaxed) }
        let worker = engine
        Task { await worker.stopAll() }
        snapshot = MixerSnapshot()
        action = .idle
        notice = nil
    }

    private func perform(_ command: Action) async {
        do {
            switch command {
            case .idle: return
            case .start(let key): try await engine.start(key)
            case .stop(let key): await engine.stop(key)
            case .scan:
                while !Task.isCancelled {
                    let result = try await engine.scan()
                    try Task.checkCancellation()
                    snapshot = result
                    if let message = result.notice { notice = message }
                    try await Task.sleep(for: .seconds(1))
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if command == .scan { reset() }
            notice = error is AudioHardwareError
                ? "Core Audio could not open this mix. Check the output and QUANT’s system audio recording permission. \(error.localizedDescription)"
                : error.localizedDescription
        }
        if !Task.isCancelled && action == command { action = .scan }
    }
}
