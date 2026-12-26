// Build with Sources/Shared.swift and Sources/Mixer.swift.
// These are offline tests using in-memory buffers. No Core Audio session is opened.
import CoreAudio
import Foundation

// The test changes this fixture only between awaited engine calls. The engine
// still builds the real tap description, aggregate configuration and IO block.
// No AudioHardwareSystem or physical device is opened by this driver.
private final class MixerFixture: MixerHardware, @unchecked Sendable {
    let output: MixerOutput
    let first: MixerKey
    let second: MixerKey
    var sources: [MixerSource]
    var fault = ""
    var acquired: [String] = []
    var released: [String] = []
    var callbacks: [AudioObjectID: AudioDeviceIOBlock] = [:]
    var reading = Set<AudioObjectID>()
    var notifications: [Int: (AudioObjectID, AudioObjectPropertySelector, MixerSignal)] = [:]
    var aggregateUIDs = Set<String>()
    private var selected: MixerKey?
    private var validations = 0
    private var watches = 0

    static func format(_ rate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                    mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                    mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
    }

    static func device(_ rate: Double = 48_000, id: AudioObjectID = 30,
                       transport: UInt32 = kAudioDeviceTransportTypeBuiltIn, input: Bool = false) throws -> MixerOutput {
        try MixerOutput(device: id, uid: "fixture-output", transport: transport,
                        streams: [MixerStream(id: 31, direction: .output, format: format(rate))], hasInput: input)
    }

    init(_ rate: Double = 48_000) throws {
        output = try Self.device(rate)
        first = MixerKey(object: 10, pid: .max - 1, output: output)!
        second = MixerKey(object: 11, pid: .max - 2, output: output)!
        sources = [MixerSource(id: first, name: "Player", playing: true),
                   MixerSource(id: second, name: "Browser", playing: true)]
    }

    var restored: Bool {
        callbacks.isEmpty && notifications.isEmpty && reading.isEmpty &&
        acquired.sorted() == released.sorted()
    }

    private func fail(_ step: String) throws {
        if fault == step { throw QError("Injected \(step) failure") }
    }

    func scan(keeping: Set<MixerKey>) throws -> MixerSnapshot {
        try fail("scan")
        return MixerSnapshot(output: "Fixture", sources: sources.filter { $0.playing || keeping.contains($0.id) })
    }

    func validate(_ key: MixerKey) throws {
        validations += 1
        try fail("validate\(validations)")
        guard sources.contains(where: { $0.id == key && $0.playing }) else { throw QError("Stale source") }
        selected = key
    }

    func makeTap(_ description: CATapDescription) throws -> MixerTap {
        try fail("create tap")
        guard let key = selected, description.isPrivate, !description.isExclusive,
              description.processes == [key.object], description.deviceUID == output.uid, description.stream == 0,
              description.muteBehavior == .mutedWhenTapped else { throw QError("Unexpected tap scope") }
        #if compiler(>=6.2)
        if #available(macOS 26, *), description.isProcessRestoreEnabled { throw QError("Persistent tap") }
        #endif
        acquired.append("tap")
        if fault == "cancel permission" { withUnsafeCurrentTask { $0?.cancel() } }
        if fault == "process exit" { sources = [] }
        return MixerTap(id: key.object + 100, read: { [self] in
            try fail("read tap")
            if fault == "wrong source" { description.processes = [key.object + 1] }
            if fault == "wrong output" { description.deviceUID = "other" }
            if fault == "unmuted" { description.muteBehavior = .unmuted }
            if fault == "global" { description.isExclusive = true }
            return (description, "tap-\(key.object)", Self.format(fault == "tap rate" ? 22_050 : output.rate))
        }, destroy: { [self] in released.append("tap") })
    }

    func makeAggregate(_ configuration: [String: Any]) throws -> MixerAggregate {
        try fail("create aggregate")
        guard let key = selected,
              let uid = configuration[kAudioAggregateDeviceUIDKey] as? String, aggregateUIDs.insert(uid).inserted,
              configuration[kAudioAggregateDeviceIsPrivateKey] as? Bool == true,
              configuration[kAudioAggregateDeviceTapAutoStartKey] as? Bool == false,
              configuration[kAudioAggregateDeviceMainSubDeviceKey] as? String == output.uid,
              let devices = configuration[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]],
              devices.count == 1, devices[0][kAudioSubDeviceUIDKey] as? String == output.uid,
              devices[0][kAudioSubDeviceInputChannelsKey] as? Int == 0,
              let taps = configuration[kAudioAggregateDeviceTapListKey] as? [[String: Any]],
              taps.count == 1, taps[0][kAudioSubTapUIDKey] as? String == "tap-\(key.object)"
        else { throw QError("Unexpected routing") }
        acquired.append("aggregate")
        return MixerAggregate(id: key.object + 200, read: { [self] in
            try fail("read aggregate")
            let input = MixerStream(id: 41, direction: .input, format: Self.format(output.rate))
            let playback = MixerStream(id: 42, direction: .output,
                                       format: Self.format(fault == "device rate" ? 22_050 : output.rate))
            return fault == "extra input" ? [input, input, playback] : [input, playback]
        }, destroy: { [self] in released.append("aggregate") })
    }

    func watch(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
               queue: DispatchQueue, signal: MixerSignal) throws -> () -> Void {
        watches += 1
        let token = watches, name = "watch\(watches)"
        try fail(name)
        notifications[token] = (object, selector, signal)
        acquired.append(name)
        return { [self] in notifications.removeValue(forKey: token); released.append(name) }
    }

    func notify(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        for (id, property, signal) in notifications.values where object == id && property == selector {
            signal.propertiesChanged(properties: [PropertyAddress(selector)])
        }
    }

    func register(_ device: AudioObjectID, callback: @escaping AudioDeviceIOBlock) throws -> MixerIO {
        try fail("register")
        guard let key = selected, device == key.object + 200 else { throw QError("Unexpected callback device") }
        acquired.append("callback")
        callbacks[key.object] = callback
        return MixerIO(start: { [self] in
            // A partial start may have already muted the app when the driver reports an error.
            reading.insert(key.object)
            acquired.append("reading")
            try fail("start")
            if fault == "cancel start" { withUnsafeCurrentTask { $0?.cancel() } }
            if fault == "change during start" { notify(output.device, kAudioDevicePropertyDeviceIsAlive) }
        }, stop: { [self] in
            reading.remove(key.object)
            released.append("reading")
        }, destroy: { [self] in
            callbacks.removeValue(forKey: key.object)
            released.append("callback")
        })
    }
}

@main
enum MixerTests {
    private static func check(_ condition: Bool, _ line: Int = #line) throws {
        if !condition { throw QError("Mixer check failed on line \(line)") }
    }

    static func main() async {
        do { try await run() }
        catch {
            print("FAIL \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func run() async throws {
        var levels = MixerLevels()
        try check(levels.target == 100)
        levels.percent = 175
        try check(levels.target == 100)
        levels.boost = true
        try check(levels.target == 175)
        levels.percent = 300
        try check(levels.target == 200)
        levels.muted = true
        try check(levels.target == 0)
        levels.boost = false
        levels.muted = false
        try check(levels.target == 100 && levels.percent == 100)
        for value in [Double.nan, .infinity, -.infinity, -20] {
            levels.percent = value
            try check(levels.target == 0)
        }

        let format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0
        )
        try check(MixerStereo.supports(format))
        var invalid = format
        invalid.mFormatFlags |= kAudioFormatFlagIsNonInterleaved
        try check(!MixerStereo.supports(invalid))
        invalid = format
        invalid.mFormatFlags = kAudioFormatFlagIsSignedInteger
        try check(!MixerStereo.supports(invalid))
        invalid = format
        invalid.mFormatFlags |= kAudioFormatFlagIsNonMixable
        try check(!MixerStereo.supports(invalid))
        invalid = format
        invalid.mFormatFlags |= kAudioFormatFlagIsSignedInteger
        try check(!MixerStereo.supports(invalid))
        invalid = format
        invalid.mBytesPerPacket = 4
        try check(!MixerStereo.supports(invalid))
        invalid = format
        invalid.mChannelsPerFrame = 1
        try check(!MixerStereo.supports(invalid))
        invalid = format
        invalid.mSampleRate = .nan
        try check(!MixerStereo.supports(invalid))

        let signal = MixerSignal()
        let renderer = MixerRenderer(rate: format.mSampleRate, signal: signal)
        func render(_ samples: [Float], at volume: Int, channels: UInt32 = 2,
                    sizeAdjustment: Int = 0) -> [Float] {
            signal.percent.store(volume, ordering: .relaxed)
            var input = samples
            var output = Array(repeating: Float(0), count: input.count)
            input.withUnsafeMutableBytes { source in
                output.withUnsafeMutableBytes { dest in
                    var src = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: channels, mDataByteSize: UInt32(source.count), mData: source.baseAddress))
                    var dst = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(dest.count + sizeAdjustment), mData: dest.baseAddress))
                    renderer.render(&src, &dst)
                }
            }
            return output
        }
        let frames: [Float] = Array(repeating: [0.25, -0.125], count: 3000).flatMap { $0 }
        let first = render(frames, at: 100)
        try check(first[0] > 0 && first[0] < 0.001)
        try check(first.suffix(2) == [0.25, -0.125])
        try check(signal.heard.load(ordering: .relaxed) && signal.received.load(ordering: .relaxed))
        try check(render(frames, at: 50).suffix(2) == [0.125, -0.0625])
        let boosted = render(frames, at: Int.max)
        try check(boosted.suffix(2) == [0.5, -0.25])
        for i in stride(from: 2, to: boosted.count, by: 2) {
            try check(boosted[i] >= boosted[i - 2] && boosted[i] - boosted[i - 2] < 0.001)
        }
        let peak = render([1.0, -0.25, -1.2, 0.4, .nan, .infinity, .greatestFiniteMagnitude, -.infinity], at: 200)
        try check(peak.allSatisfy { $0.isFinite && abs($0) <= 1 })
        try check(peak.prefix(2) == [1, -0.25] && peak.suffix(4).allSatisfy { $0 == 0 })
        let recovery = render(frames, at: 200)
        try check(recovery[0] < recovery[recovery.count - 2] && recovery[recovery.count - 2] < 0.5)
        try check(render(frames, at: 0).suffix(2) == [0, 0])
        try check(render(frames, at: Int.min).allSatisfy { $0 == 0 })

        // A changed buffer size or channel layout stops processing, even on a later valid buffer.
        try check(render(frames, at: 100, sizeAdjustment: -4).allSatisfy { $0 == 0 })
        try check(signal.invalid.load(ordering: .relaxed))
        try check(render(frames, at: 100).allSatisfy { $0 == 0 })
        signal.invalid.store(false, ordering: .relaxed)
        try check(render(frames, at: 100, channels: 1).allSatisfy { $0 == 0 })
        try check(signal.invalid.load(ordering: .relaxed))
        signal.invalid.store(false, ordering: .relaxed)
        signal.propertiesChanged(properties: [PropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)])
        try check(render(frames, at: 200).allSatisfy { $0 == 0 })
        print("PASS controls, invalid PCM data and buffer validation")
        try await exerciseAudio()
        try await exerciseRoutes()
        try await exerciseWatchdog()
        try await exerciseFailures()
    }

    // Invoke the exact IO block registered by the route, with HAL-style zeroed
    // output plus a pair of sentinel samples outside the declared buffer.
    private static func send(_ samples: [Float], to callback: AudioDeviceIOBlock,
                             channels: UInt32 = 2) throws -> [Float] {
        var input = samples
        var output = Array(repeating: Float(0), count: samples.count) + [2, -2]
        let stamp = AudioTimeStamp()
        withUnsafePointer(to: stamp) { time in
            input.withUnsafeMutableBytes { source in
                output.withUnsafeMutableBytes { destination in
                    let count = UInt32(source.count)
                    var src = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: channels, mDataByteSize: count, mData: source.baseAddress))
                    var dst = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: count, mData: destination.baseAddress))
                    callback(time, &src, time, &dst, time)
                }
            }
        }
        try check(output.suffix(2) == [2, -2] && samples == input)
        output.removeLast(2)
        return output
    }

    private static func exerciseAudio() async throws {
        for rate in [8000, 44100, 48000, 88200, 96000, 192000, 384000] {
            let driver = try MixerFixture(Double(rate))
            let engine = MixerEngine(hardware: driver)
            let key = driver.first
            try await engine.start(key)
            let scan = try await engine.scan()
            guard let callback = driver.callbacks[key.object],
                  let signal = scan.sources.first(where: { $0.id == key })?.signal else {
                throw QError("No registered callback")
            }
            // Irregular blocks must not reset the gain ramp at packet boundaries.
            let ramp = Double(rate) * 0.025
            var frame = 0
            let lengths = [1, 13, 31, 127, 512]
            var block = 0
            while frame < Int(ceil(ramp)) {
                let count = min(Int(ceil(ramp)) - frame, lengths[block % lengths.count])
                let samples = (0..<(count * 2)).map { Float(($0 * 13 + block) % 29 - 14) / 32 }
                let actual = try send(samples, to: callback)
                for index in samples.indices {
                    let level = Float(min(1, Double(frame + index / 2 + 1) / ramp))
                    try check(abs(actual[index] - level * samples[index]) < 0.0000001)
                }
                try check(actual.count == samples.count)
                frame += count
                block += 1
            }
            let batch = Array(repeating: Float(0.5), count: Int(ceil(ramp)) * 2)
            signal.percent.store(0, ordering: .relaxed)
            let silent = try send(batch, to: callback)
            try check(silent.suffix(2) == [0, 0] && silent[silent.count - 3] > 0)
            signal.percent.store(200, ordering: .relaxed)
            _ = try send(batch, to: callback)
            try check(try send(batch, to: callback).suffix(2) == [1, 1])
            try check(try send([1, -0.5], to: callback) == [1, -0.5])
            signal.percent.store(100, ordering: .relaxed)
            // More than twenty limiter release constants must restore exact unity.
            var last: Float?
            for _ in 0..<80 { last = try send(batch, to: callback).last }
            try check(last == 0.5)
            await engine.stop(key)
            try check(driver.restored && driver.acquired.reversed().elementsEqual(driver.released))
            try check(try send(batch, to: callback).allSatisfy { $0 == 0 })
            print("PASS \(rate) Hz · 25 ms ramp, mute, peak control, 2 s recovery, stopped callback")
        }
    }

    private static func exerciseRoutes() async throws {
        let driver = try MixerFixture()
        let engine = MixerEngine(hardware: driver)
        let a = driver.first, b = driver.second
        try check(MixerKey(object: 1, pid: getpid(), output: driver.output) == nil)
        try check(MixerKey(object: kAudioObjectUnknown, pid: 1, output: driver.output) == nil)
        try check(MixerKey(object: 1, pid: 0, output: driver.output) == nil)
        let data = [AudioObjectID(8), driver.output.device].withUnsafeBytes { Data($0) }
        try check(a.usesOutput(in: data) && !a.usesOutput(in: data.dropLast()))
        try check(!a.usesOutput(in: Data()))
        for transport in [kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate,
                          kAudioDeviceTransportTypeVirtual] {
            try check((try? MixerFixture.device(transport: transport)) == nil)
        }
        try check((try? MixerFixture.device(input: true)) == nil)
        let initial = try await engine.scan()
        try check(initial.sources.map(\.id) == [b, a] && driver.acquired.isEmpty)
        try await engine.start(a)
        try await engine.start(a)
        try await engine.start(b)
        let paired = try await engine.scan()
        guard let first = paired.sources.last?.signal, let second = paired.sources.first?.signal,
              let cbA = driver.callbacks[a.object], let cbB = driver.callbacks[b.object] else {
            throw QError("Missing simultaneous routes")
        }
        try check(driver.reading == [a.object, b.object] && driver.aggregateUIDs.count == 2)
        let sample = Array(repeating: Float(0.25), count: 5000)
        first.percent.store(30, ordering: .relaxed)
        second.percent.store(175, ordering: .relaxed)
        try check(try send(sample, to: cbA).last == 0.075)
        try check(try send(sample, to: cbB).last == 0.4375)

        // Mark just one app paused, then resume without losing its selected level.
        let now = ContinuousClock.now
        driver.sources[0] = MixerSource(id: a, name: "Player", playing: false)
        let paused = try await engine.scan(at: now + .seconds(10))
        try check(paused.sources.last?.signal === first && paused.sources.last?.playing == false)
        driver.sources[0] = MixerSource(id: a, name: "Player", playing: true)
        try check(try send(sample, to: cbA).last == 0.075)
        driver.notify(a.object + 100, kAudioTapPropertyFormat)
        try check(try send(sample, to: cbA).allSatisfy { $0 == 0 })
        try check(try send(sample, to: cbB).last == 0.4375)
        let changed = try await engine.scan(at: now + .seconds(11))
        try check(changed.notice != nil && driver.reading == [b.object])
        try check(changed.sources.last?.signal == nil && changed.sources.first?.signal === second)
        driver.notify(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        try check(try send(sample, to: cbB).allSatisfy { $0 == 0 })
        _ = try await engine.scan(at: now + .seconds(12))
        try check(driver.restored)

        // A reconnected device has the same UID but a different hardware object.
        try await engine.start(a)
        let replacement = MixerKey(object: a.object, pid: a.pid, output: try MixerFixture.device(id: 33))!
        driver.sources[0] = MixerSource(id: replacement, name: "Player", playing: true)
        let replaced = try await engine.scan()
        try check(replaced.notice != nil && replaced.sources.last?.signal == nil && driver.restored)
        driver.sources[0] = MixerSource(id: a, name: "Player", playing: true)
        try await engine.start(a)
        driver.sources.removeFirst()
        let gone = try await engine.scan()
        try check(gone.sources.count == 1 && gone.notice != nil && driver.restored)
        try await engine.start(b)
        await engine.stopAll()
        await engine.stopAll()
        try check(driver.restored)
        print("PASS independent concurrent routes, pause/resume, tap and output changes, PID exit, stop all")
    }

    private static func exerciseWatchdog() async throws {
        let driver = try MixerFixture()
        let engine = MixerEngine(hardware: driver)
        try await engine.start(driver.first)
        guard let callback = driver.callbacks[driver.first.object] else { throw QError("Missing callback") }
        let base = ContinuousClock.now
        for second in 1...4 {
            _ = try send([0, 0], to: callback)
            let scan = try await engine.scan(at: base + .seconds(second))
            try check(scan.sources.last?.signal != nil)
            try check(scan.sources.last?.awaitingSignal == (second >= 2))
        }
        _ = try send([0, 0.25], to: callback)
        let active = try await engine.scan(at: base + .seconds(5))
        try check(active.sources.last?.awaitingSignal == false)
        // A stream can continue delivering silent buffers after audible playback.
        // Explicit pauses and user-controlled mute must not cause stale warnings.
        for second in 6...7 {
            _ = try send([0, 0], to: callback)
            let scan = try await engine.scan(at: base + .seconds(second))
            try check(scan.sources.last?.awaitingSignal == (second == 7))
        }
        driver.sources[0] = MixerSource(id: driver.first, name: "Player", playing: false)
        let paused = try await engine.scan(at: base + .seconds(18))
        try check(paused.sources.last?.signal != nil && paused.sources.last?.awaitingSignal == false)
        driver.sources[0] = MixerSource(id: driver.first, name: "Player", playing: true)
        _ = try send([0, 0], to: callback)
        let resumed = try await engine.scan(at: base + .seconds(19))
        try check(resumed.sources.last?.awaitingSignal == false)
        _ = try send([0, 0], to: callback)
        let silent = try await engine.scan(at: base + .seconds(20))
        try check(silent.sources.last?.awaitingSignal == true)
        silent.sources.last?.signal?.percent.store(0, ordering: .relaxed)
        _ = try send([0.25, 0], to: callback)
        let muted = try await engine.scan(at: base + .seconds(21))
        try check(muted.sources.last?.awaitingSignal == false)
        for second in 22...24 {
            _ = try send([], to: callback)
            let scan = try await engine.scan(at: base + .seconds(second))
            try check((scan.sources.last?.signal == nil) == (second == 24))
        }
        try check(driver.restored)
        try await engine.start(driver.second)
        guard let newCallback = driver.callbacks[driver.second.object] else { throw QError("Missing new callback") }
        _ = try send([1, 1], to: newCallback, channels: 1)
        let invalid = try await engine.scan()
        try check(invalid.notice != nil && driver.restored)
        print("PASS repeated silence, recovery, pause and mute, zero-frame timeout after 3 s, channel-layout change")
    }

    private static func exerciseFailures() async throws {
        let failures = ["validate1", "create tap", "validate2", "cancel permission", "process exit", "read tap",
                        "wrong source", "wrong output", "global", "unmuted", "tap rate", "create aggregate",
                        "read aggregate", "extra input", "device rate", "watch1", "watch2", "watch3",
                        "watch4", "watch5", "watch6", "register", "validate3", "start", "cancel start",
                        "change during start", "validate4"]
        for fault in failures {
            let driver = try MixerFixture()
            let engine = MixerEngine(hardware: driver)
            driver.fault = fault
            // Use a separate task so simulated cancellation cannot cancel the test itself.
            let started = await Task { try await engine.start(driver.first) }.result
            if case .success = started { throw QError("Route unexpectedly started after \(fault)") }
            guard driver.restored && driver.acquired.reversed().elementsEqual(driver.released) else {
                throw QError("Incomplete cleanup after \(fault) · \(driver.acquired) / \(driver.released)")
            }
        }
        let driver = try MixerFixture()
        let engine = MixerEngine(hardware: driver)
        try await engine.start(driver.first)
        try await engine.start(driver.second)
        driver.fault = "scan"
        let failedScan = try? await engine.scan()
        try check(failedScan == nil && driver.restored)
        print("PASS \(failures.count) interrupted startup scenarios and failed rescan cleanup")
    }
}
