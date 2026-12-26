import AppKit
import Combine
import CoreServices
import Darwin

// The only server is this test's IPv4 loopback socket. It serves synthetic
// bytes on a system-assigned port and never reads from a path in a request.
private final class LimiterServer {
    static let path = "/Test%20payload.bin?token=fake%22value%0A&range=%5B1%5D"
    private let listener: DispatchSourceRead
    private let origin: String

    init(bytes: Data) throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw QError("Could not create the loopback socket.") }
        var local = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        local.sin_len = UInt8(size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, size) == 0 && getsockname(socket, $0, &size) == 0
            }
        }
        guard bound, listen(socket, 4) == 0, fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else {
            Darwin.close(socket)
            throw QError("Could not start the loopback server.")
        }
        origin = "http://127.0.0.1:\(UInt16(bigEndian: local.sin_port))"
        listener = DispatchSource.makeReadSource(fileDescriptor: socket, queue: DispatchQueue(label: "test.limiter"))
        listener.setCancelHandler { Darwin.close(socket) }
        listener.setEventHandler {
            let client = accept(socket, nil, nil)
            guard client >= 0 else { return }
            defer { Darwin.close(client) }
            var one: Int32 = 1
            var timeout = timeval(tv_sec: 6, tv_usec: 0)
            guard fcntl(client, F_SETFL, 0) == 0,
                  setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
                  setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { return }
            let stream = FileHandle(fileDescriptor: client, closeOnDealloc: false)
            var request = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                let count = recv(client, &buffer, buffer.count, 0)
                guard request.count < 8192, count > 0 else { return }
                request.append(contentsOf: buffer.prefix(count))
            }
            let fields = String(decoding: request, as: UTF8.self).split(separator: " ")
            guard fields.count >= 3, fields[0] == "GET" else { return }

            var status = "200 OK"
            var headers = ""
            var body = Data()
            var declared: Int?
            switch String(fields[1]) {
            case Self.path: body = bytes
            case "/redirect.bin":
                status = "302 Found"
                headers = "Location: \(Self.path)\r\n"
            case "/loop.bin":
                status = "302 Found"
                headers = "Location: /loop.bin\r\n"
            case "/truncated.bin":
                body = bytes.prefix(256)
                declared = bytes.count
            case "/empty.bin": break
            case "/proxy.bin":
                status = "203 Non-Authoritative Information"
                body = bytes.prefix(41)
            case "/none.bin": status = "204 No Content"
            case "/pending.bin": status = "202 Accepted"
            case "/partial.bin":
                status = "206 Partial Content"
                headers = "Content-Range: bytes 0-255/\(bytes.count)\r\n"
                body = bytes.prefix(256)
            default: status = "404 Not Found"
            }
            let response = "HTTP/1.1 \(status)\r\n\(headers)Content-Length: \(declared ?? body.count)\r\nConnection: close\r\n\r\n"
            try? stream.write(contentsOf: Data(response.utf8) + body)
        }
        listener.resume()
    }

    func stop() { listener.cancel() }
    func url(_ path: String) -> URL { QLimitedDownload.address(origin + path)! }
}

@MainActor private final class SimulatedPanel: QCoverPanel {
    let displayID: UInt32
    let interval: ClosedRange<Date>
    var occlusionState = NSWindow.OcclusionState.visible
    var stop: (() -> Void)?
    var frame = CGRect.zero
    var showCount = 0
    var closeCount = 0
    var frameChanges = 0

    init(_ display: QDisplayCover.Display, _ interval: ClosedRange<Date>) {
        displayID = display.id
        self.interval = interval
    }

    func setFrame(_ frame: NSRect, display: Bool) { self.frame = frame; frameChanges += 1 }
    func makeKeyAndOrderFront(_ sender: Any?) { showCount += 1 }
    func close() { closeCount += 1 }
}

// Never create windows, inspect displays or post system notifications.
@main enum PrivacyTests {
    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw QError(message) }
    }

    @MainActor static func transfers() async throws {
        // Even a machine with proxy environment variables must stay on loopback.
        for key in ["no_proxy", "NO_PROXY"] {
            try check(setenv(key, "127.0.0.1", 1) == 0 &&
                      ProcessInfo.processInfo.environment[key] == "127.0.0.1", "Cannot isolate loopback traffic.")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("LimiterTests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let scratch = root.appendingPathComponent("Requests in progress", isDirectory: true)
        let output = root.appendingPathComponent("Completed files", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        UserDefaults.standard.setVolatileDomain(["outputDirectory": output.path], forName: UserDefaults.argumentDomain)
        try check(Q.outputDirectory.standardizedFileURL == output.standardizedFileURL, "Test output escaped its folder.")

        let bytes = Data((0..<375_000).map { UInt8(truncatingIfNeeded: $0 * 37 + $0 / 257) })
        let server = try LimiterServer(bytes: bytes)
        defer { server.stop() }
        let direct = server.url(LimiterServer.path)
        let fastRate = QLimitedDownload.rate("1000", unit: .bits)!
        let slowRate = QLimitedDownload.rate("1", unit: .bits)!
        let start = ProcessInfo.processInfo.systemUptime
        var shortUpdates: [Int64] = []
        let fast = try await QLimitedDownload.fetch(direct, rate: fastRate, temporaryDirectory: scratch) { shortUpdates.append($0) }
        let fastTime = ProcessInfo.processInfo.systemUptime - start
        try check(try Data(contentsOf: fast) == bytes, "The direct request changed the payload.")
        try check(shortUpdates.last == Int64(bytes.count), "A short transfer did not report its final byte count.")
        try check(fast.lastPathComponent.hasPrefix("Test payload-") && fast.pathExtension == "bin", "Wrong filename.")
        let quarantine = try fast.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        try check(quarantine != nil, "The completed file is missing download quarantine metadata.")

        var samples = [Int64]()
        let slowStart = ProcessInfo.processInfo.systemUptime
        let slow = try await QLimitedDownload.fetch(direct, rate: slowRate, temporaryDirectory: scratch) {
            samples.append($0)
        }
        let slowTime = ProcessInfo.processInfo.systemUptime - slowStart
        print(String(format: "Loopback %d bytes, 1000 Mbps %.3f s, 1 Mbps %.3f s, %d progress updates.",
                     bytes.count, fastTime, slowTime, samples.count))
        try check(try Data(contentsOf: slow) == bytes && slow != fast, "The second download changed or replaced the first.")
        try check(samples == samples.sorted() && samples.contains { $0 > 0 && $0 < bytes.count },
                  "No measurable in-flight progress.")
        try check(samples.last == Int64(bytes.count), "The final count was stuck at the previous progress sample.")
        // curl limits a rolling average. Allow for buffering and a slow CI host.
        let nominal = Double(bytes.count) / Double(slowRate)
        try check(slowTime >= nominal - 1.0 && slowTime > fastTime + 0.75, "The slower rate failed to limit the download.")
        let redirect = try await QLimitedDownload.fetch(server.url("/redirect.bin"), rate: fastRate,
                                                       temporaryDirectory: scratch) { _ in }
        try check(try Data(contentsOf: redirect) == bytes, "The redirect changed the payload.")
        let empty = try await QLimitedDownload.fetch(server.url("/empty.bin"), rate: fastRate,
                                                    temporaryDirectory: scratch) { _ in }
        try check(try Data(contentsOf: empty).isEmpty, "A valid zero-byte file should be preserved.")
        let proxy = try await QLimitedDownload.fetch(server.url("/proxy.bin"), rate: fastRate,
                                                    temporaryDirectory: scratch) { _ in }
        try check(try Data(contentsOf: proxy) == bytes.prefix(41), "The complete HTTP 203 response was lost.")
        try await sustainedTransfer(block: bytes, scratch: scratch)
        let completed = try fm.contentsOfDirectory(atPath: output.path).sorted()
        try check(completed.count == 6, "Unexpected number of completed files.")
        try check(try fm.contentsOfDirectory(atPath: scratch.path).isEmpty, "A finished transfer left temporary files.")

        var received: Int64 = 0
        let running = Task {
            try await QLimitedDownload.fetch(direct, rate: 12_500, temporaryDirectory: scratch) { received = $0 }
        }
        defer { running.cancel() }
        let deadline = ContinuousClock.now + .seconds(4)
        while received == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        try check(received > 0 && received < bytes.count, "The cancellable download never started.")
        let working = try fm.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
        try check(working.count == 1, "Missing transfer folder.")
        try check(try fm.contentsOfDirectory(atPath: working[0].path) == ["download.part"],
                  "The private request should disappear once the file starts downloading.")
        let cancelStart = ProcessInfo.processInfo.systemUptime
        running.cancel()
        do {
            _ = try await running.value
            throw QError("Cancellation produced a file.")
        } catch is CancellationError {}
        try check(try fm.contentsOfDirectory(atPath: scratch.path).isEmpty, "Cancelled transfer left temporary files.")
        let cancelTime = (ProcessInfo.processInfo.systemUptime - cancelStart) * 1000
        print(String(format: "Cancelled after %lld bytes in %.1f ms. No request or partial file remained.", received, cancelTime))

        var accepted = [String]()
        let errors = [("/missing.bin", "404"), ("/loop.bin", "(47)"), ("/truncated.bin", "(18)"),
                      ("/none.bin", "HTTP 204"), ("/pending.bin", "HTTP 202"), ("/partial.bin", "HTTP 206")]
        for (path, expected) in errors {
            do {
                _ = try await QLimitedDownload.fetch(server.url(path), rate: fastRate,
                                                     temporaryDirectory: scratch) { _ in }
                accepted.append(path)
            } catch let error as QError {
                try check(error.message.contains(expected), "Wrong failure for \(path): \(error.message)")
            }
            try check(try fm.contentsOfDirectory(atPath: scratch.path).isEmpty, "Leftovers after \(path)")
        }
        try check(accepted.isEmpty, "Accepted incomplete or missing files: \(accepted)")
        try check(try fm.contentsOfDirectory(atPath: output.path).sorted() == completed,
                  "A failed or cancelled transfer published a file.")
        print("Redirect, quarantine, empty file, 404, loop, truncation and HTTP 202/204/206 checked.")
    }

    @MainActor static func sustainedTransfer(block: Data, scratch: URL) async throws {
        var payload = Data()
        for i in 0..<32 {
            payload.append(block)
            payload[payload.count - 1] = UInt8(i)
        }
        let server = try LimiterServer(bytes: payload)
        defer { server.stop() }
        let rate = QLimitedDownload.rate("24", unit: .bits)!
        let began = ProcessInfo.processInfo.systemUptime
        var updates: [QLimitedDownload.Sample] = []
        let copy = try await QLimitedDownload.fetch(server.url(LimiterServer.path), rate: rate, temporaryDirectory: scratch) { bytes in
            updates.append(.init(bytes: bytes, elapsed: ProcessInfo.processInfo.systemUptime - began, unit: .bits))
        }
        guard let last = updates.last else { throw QError("No progress reported.") }
        try check(try Data(contentsOf: copy) == payload, "Sustained download did not match all 32 blocks.")
        try check(last.bytes == Int64(payload.count) && updates.map(\.bytes) == updates.map(\.bytes).sorted(),
                  "Stale progress during a sustained transfer.")
        let bytes = QLimitedDownload.Sample(bytes: last.bytes, elapsed: last.elapsed, unit: .bytes)
        try check(abs(last.average - bytes.average * 8) < 0.0001 && last.detail.contains("Mbps") && bytes.detail.contains("MB/s"),
                  "Displayed throughput disagrees between units.")
        try check(last.elapsed >= Double(payload.count) / Double(rate) - 1, "The sustained download bypassed its rate limit.")
        print(String(format: "%lld bytes, 24 Mbps requested, %.2f Mbps average in %.3f s, %d updates including completion.",
                     last.bytes, last.average, last.elapsed, updates.count))
    }

    static func requestCleanup(_ data: Data) async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("PrivacyTests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let sibling = root.appendingPathComponent("unrelated")
        try Data().write(to: sibling)
        let requests = QLimitedDownload.requests
        let first = try requests.prepare(data, in: root)
        let folder = first.deletingLastPathComponent()
        let directoryMode = try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber
        let mode = try fm.attributesOfItem(atPath: first.path)[.posixPermissions] as? NSNumber
        precondition(directoryMode?.intValue == 0o700 && mode?.intValue == 0o600)
        let content = try Data(contentsOf: first)
        precondition(content == data)
        _ = try await requests.withLink(first) { "200" }
        precondition(!fm.fileExists(atPath: first.path))
        requests.finish(first)
        precondition(!fm.fileExists(atPath: folder.path))

        let second = try requests.prepare(data, in: root)
        let partial = second.deletingLastPathComponent().appendingPathComponent("download.part")
        try Data().write(to: partial)
        let cancelled = Task {
            try await requests.withLink(second) {
                try await Task.sleep(for: .seconds(5))
                return "200"
            }
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Cancellation was ignored")
        } catch is CancellationError {}
        precondition(!fm.fileExists(atPath: second.path) && fm.fileExists(atPath: partial.path))

        // Simulate quit before the cancelled task has removed its partial file,
        // with another request still waiting for its first byte.
        let third = try requests.prepare(data, in: root)
        precondition(fm.fileExists(atPath: third.path))
        QLimitedDownload.cleanupForTermination()
        QLimitedDownload.cleanupForTermination()
        requests.finish(second)
        let late = try? requests.prepare(data, in: root)
        precondition(late == nil)
        let remaining = try fm.contentsOfDirectory(atPath: root.path)
        precondition(remaining == ["unrelated"])
    }

    @MainActor static func coverEvents() async throws {
        typealias Display = QDisplayCover.Display
        let main = Display(id: 1, name: "Primary", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let second = Display(id: 2, name: "External", frame: CGRect(x: -1920, y: 42, width: 1920, height: 1080))
        let moved = Display(id: 2, name: "External", frame: CGRect(x: 1440, y: -320, width: 1080, height: 1920))
        var screens = [main, second]
        var panels = [SimulatedPanel]()
        let cover = QDisplayCover(displays: { screens }) { display, interval in
            let panel = SimulatedPanel(display, interval)
            panels.append(panel)
            return panel
        }
        let app = NotificationCenter()
        let workspace = NotificationCenter()
        let observer = QCoverEvents.interruptions(app: app, workspace: workspace).sink { _ in
            cover.interruptIfNeeded()
        }
        defer { observer.cancel(); cover.stop() }
        cover.refresh()
        try check(cover.selection == main.id, "The primary display was not selected initially.")
        cover.selection = second.id
        cover.start(duration: .thirtySeconds)
        cover.start(duration: .fiveMinutes)
        try check(panels.count == 1, "Starting twice must not stack cover windows.")
        let original = panels[0]
        let previousAction = original.stop
        try check(original.showCount == 1 && original.displayID == second.id && original.frame == second.frame,
                  "The cover missed the selected display.")
        try check(original.interval == cover.interval, "The main view and the cover use different countdowns.")
        for _ in 0..<500 { cover.refresh() }
        try check(original.frameChanges == 1, "Unchanged screen notifications caused unnecessary redraws.")
        // A delayed picker event must not move an active cover to another display.
        cover.selection = main.id
        cover.refresh()
        try check(cover.selection == second.id && original.frame == second.frame, "Lost the covered screen after a picker change.")
        screens = [moved, main]
        cover.refresh()
        try check(original.frame == moved.frame && cover.selection == moved.id && original.frameChanges == 2,
                  "The cover lost a moved display.")
        app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        cover.visibilityChanged(original)
        try check(cover.interval != nil, "A visible cover closed unexpectedly.")
        screens = [main]
        cover.refresh()
        try check(original.closeCount == 1 && original.stop == nil && cover.interval == nil &&
                  cover.selection == main.id && !cover.message.isEmpty, "Unplugging a covered display left a stale cover.")

        cover.start(duration: .oneMinute)
        guard let next = panels.last else { throw QError("Could not start the next cover.") }
        original.occlusionState = []
        cover.visibilityChanged(original)
        previousAction?()
        try check(cover.interval != nil, "A stop action from the old cover closed its replacement.")
        next.occlusionState = []
        cover.visibilityChanged(next)
        try check(next.closeCount == 1 && cover.interval == nil, "A fully obscured cover stayed active.")

        cover.stop()
        screens = [main, second]
        cover.refresh()
        cover.selection = second.id
        screens = [main]
        let before = panels.count
        cover.start(duration: .fifteenSeconds)
        try check(panels.count == before, "A disappearing display must not cover an unintended one.")
        try check(!cover.message.isEmpty, "Unplugging a display just before Start produced no feedback.")

        let events = [(app, NSApplication.willHideNotification), (app, NSApplication.willTerminateNotification),
                      (workspace, NSWorkspace.sessionDidResignActiveNotification), (workspace, NSWorkspace.willSleepNotification),
                      (workspace, NSWorkspace.screensDidSleepNotification)]
        for (center, event) in events {
            cover.start(duration: .oneMinute)
            try check(cover.interval != nil, "Cover failed to restart.")
            let current = panels.last!
            center.post(name: event, object: nil)
            try check(cover.interval == nil && current.closeCount == 1, "Ignored \(event.rawValue).")
        }
        cover.start(duration: .thirtySeconds)
        panels.last?.stop?()
        try check(cover.interval == nil && panels.last?.closeCount == 1, "The manual stop action failed.")

        let cycleStart = ProcessInfo.processInfo.systemUptime
        var stale: (() -> Void)?
        for i in 0..<100 {
            screens = i.isMultiple(of: 2) ? [main, second] : [moved, main]
            cover.refresh()
            cover.selection = second.id
            cover.start(duration: .oneMinute)
            let current = panels.last!
            stale?()
            try check(current.displayID == second.id && current.closeCount == 0, "A stale action exposed a new display.")
            stale = current.stop
            if i.isMultiple(of: 2) { current.stop?() }
            else { screens = [main]; cover.refresh() }
            try check(current.closeCount == 1 && current.stop == nil && cover.interval == nil, "A restart left a cover active.")
            await Task.yield()
        }
        print(String(format: "500 unchanged notifications, one frame setup. 100 simulated cover starts and stops in %.1f ms.",
                     (ProcessInfo.processInfo.systemUptime - cycleStart) * 1000))
        let began = ContinuousClock.now
        cover.start(duration: .fifteenSeconds)
        while cover.interval != nil && .now - began < .seconds(21) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = ContinuousClock.now - began
        try check(elapsed >= .seconds(15) && cover.interval == nil && panels.last?.closeCount == 1,
                  "The cover did not expire after the selected interval.")
        print("Cover controller with simulated panels. Selection, moves, disconnects, occlusion, five events and manual stop passed. Timeout after \(elapsed).")
    }

    static func main() async {
        do {
            try await run()
        } catch {
            print("Privacy test failed: \(error.localizedDescription)")
            exit(1)
        }
    }

    static func run() async throws {
        typealias Download = QLimitedDownload
        let limits: [(String, Download.Unit, Int)] = [
            ("25", .bits, 3_125_000), ("3,125", .bytes, 3_125_000),
            ("0.1", .bits, 12_500), ("0.0125", .bytes, 12_500),
            ("10000", .bits, 1_250_000_000), ("1250", .bytes, 1_250_000_000)
        ]
        for (text, unit, expected) in limits {
            precondition(Download.rate(text, unit: unit) == expected)
        }
        for text in ["", "0", "0.001", "-1", "10001", "NaN", "1e2", "2..2", "2\n--help", "1 Mbps"] {
            precondition(Download.rate(text, unit: .bits) == nil)
        }
        precondition(Download.rate("1250.1", unit: .bytes) == nil)
        precondition(Download.rate("0,0124", unit: .bytes) == nil)

        for text in [
            "", "--help", "file:///example", "ftp://example.invalid/a.zip", "data:text/html,test",
            "https://", "http:///missing-host", "https://user:pass@example.invalid/",
            "http://example.invalid:0", "http://example.invalid:65536", "http://bad%0dhost.invalid",
            "https://example.invalid%40other.invalid/", "https://example.invalid/a\noutput = bad",
            "https://example.invalid/a\"b", "https://example.invalid/a\\b",
            "https://example.invalid/" + String(repeating: "a", count: 16_384)
        ] {
            precondition(Download.address(text) == nil, "Accepted an invalid URL")
        }
        let raw = "https://example.invalid/My%20file.zip?token=sample%22token%0A"
        let url = Download.address(" \(raw)#ignored\n")!
        let data = try Download.configuration(for: url)
        precondition(String(decoding: data, as: UTF8.self) == "url = \"\(raw)\"\n")
        precondition(Download.filename(url) == ("My file", "zip"))
        precondition(Download.filename(Download.address("https://example.invalid/")!) == ("Download", "bin"))
        let name = Download.filename(Download.address("https://example.invalid/%2e%2e%2farchive.x%2fy")!)
        precondition(!name.stem.contains("/") && !name.stem.hasPrefix(".") && name.ext == "bin")

        let config = URL(fileURLWithPath: "/sample path/config")
        let partial = URL(fileURLWithPath: "/sample path/download.part")
        let http = Download.address("http://[::1]:8080/test.zip")!
        for (link, redirects) in [(url, "=https"), (http, "=http,https")] {
            let args = Download.arguments(link, rate: 3_125_000, config: config, partial: partial)
            func value(_ option: String) -> String { args[args.firstIndex(of: option)! + 1] }
            precondition(args.first == "--disable" && args.contains("--globoff"))
            precondition(args.contains("--fail") && args.contains("--disallow-username-in-url"))
            precondition(value("--proto") == "=http,https" && value("--proto-redir") == redirects)
            precondition(value("--max-redirs") == "5" && value("--limit-rate") == "3125000")
            precondition(value("--config") == config.path && value("--output") == partial.path)
            precondition(!args.joined().contains("token") && !args.contains(link.absoluteString))
        }

        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        precondition(QCoverDuration.allCases.map(\.rawValue) == [15, 30, 60, 300])
        for duration in QCoverDuration.allCases {
            let interval = duration.interval(from: start)
            precondition(interval.lowerBound == start)
            precondition(interval.upperBound.timeIntervalSince(start) == TimeInterval(duration.rawValue))
        }
        async let covers: Void = coverEvents()
        try await transfers()
        try await covers
        try await requestCleanup(data)
        print("Privacy tests passed. Download settings, cancellation, quit cleanup, cover durations and events checked offline.")
    }
}
