// Compile with Shared.swift and Recovery.swift. Pass an existing scratch folder.
// All inputs are synthetic. The Trash operation itself is never invoked.
import Foundation
import Darwin

@main
enum RecoveryTests {
    static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw QError(message) }
    }

    static func rejects(_ message: String, _ block: @Sendable () async throws -> Void) async throws {
        do { try await block() } catch { return }
        throw QError(message)
    }

    static func requiresRescan(_ app: RecoveryDisk.AppInfo, disk: RecoveryDisk) async throws {
        do {
            try await disk.validateForTrash(app)
        } catch {
            try check(error.localizedDescription.contains("changed"), "An app replacement was not detected.")
            return
        }
        throw QError("A changed app was accepted.")
    }

    static func removeFixtures(_ root: URL) {
        let fm = FileManager.default
        if let entries = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let file as URL in entries {
                var attributes = stat()
                if lstat(file.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
                   attributes.st_flags & UInt32(UF_IMMUTABLE) != 0 {
                    _ = lchflags(file.path, attributes.st_flags & ~UInt32(UF_IMMUTABLE))
                }
            }
        }
        try? fm.removeItem(at: root)
    }

    static func verifyMetadata(_ source: URL, output: URL, bytes: Data, disk: RecoveryDisk) async throws {
        let fm = FileManager.default
        let date = Date(timeIntervalSince1970: 1_680_000_000)
        try bytes.write(to: source)
        try fm.setAttributes([.posixPermissions: 0o751, .modificationDate: date], ofItemAtPath: source.path)
        let key = "org.quant.recovery.fixture"
        let attribute = Data("Synthetic metadata".utf8)
        let status = attribute.withUnsafeBytes { setxattr(source.path, key, $0.baseAddress, $0.count, 0, 0) }
        try check(status == 0, "Could not write the metadata fixture.")
        try fm.setAttributes([.immutable: true], ofItemAtPath: source.path)
        let existing = output.appendingPathComponent(source.lastPathComponent)
        try Data("keep".utf8).write(to: existing)
        let restored = try await disk.recover(source, to: output)
        try check(restored.lastPathComponent == "Locked (2).bin", "Locked-file conflict handling failed.")
        try check(try Data(contentsOf: existing) == Data("keep".utf8), "Overwrote an existing file.")
        for item in [source, restored] {
            let values = try fm.attributesOfItem(atPath: item.path)
            try check(values[.immutable] as? Bool == true, "Source or restored copy lost its Finder lock.")
            try check(values[.posixPermissions] as? Int == 0o751, "Permissions changed.")
            try check(values[.modificationDate] as? Date == date, "Modification date changed.")
            var actual = Data(count: attribute.count)
            let count = actual.withUnsafeMutableBytes { getxattr(item.path, key, $0.baseAddress, $0.count, 0, 0) }
            try check(count == attribute.count && actual == attribute, "Extended attribute changed.")
            try check(try Data(contentsOf: item) == bytes, "Binary content changed.")
        }
        print("Restore: \(bytes.count) bytes, permissions, timestamp, extended attribute and Finder locks preserved.")
    }

    static func verifyBatch(_ source: URL, destination: URL, disk: RecoveryDisk) async throws {
        let fm = FileManager.default
        let count = 900
        func payload(_ i: Int) -> Data { Data("Batch record \(i)\n".utf8) + Data(repeating: UInt8(truncatingIfNeeded: i), count: 4096) }
        for i in 0..<count {
            let file = source.appendingPathComponent("record-\(i)")
            try payload(i).write(to: file)
            if i.isMultiple(of: 8) { try fm.setAttributes([.immutable: true], ofItemAtPath: file.path) }
        }
        let clock = ContinuousClock()
        for cancel in [true, false] {
            let task = Task.detached { try await disk.recover(source, to: destination) }
            let start = clock.now
            // Observe a real, partially copied tree. Do not rely on a fixed delay to cancel.
            var observed = 0
            while start.duration(to: clock.now) < .seconds(10) {
                let entries = try fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
                if let stage = entries.first(where: { $0.lastPathComponent.hasPrefix(".quant-restore-") }),
                   let files = try? fm.contentsOfDirectory(atPath: stage.appendingPathComponent("item").path),
                   files.contains(where: { Int($0.dropFirst(7))?.isMultiple(of: 8) == true }) {
                    observed = files.count
                    break
                }
                if !entries.isEmpty && !entries.contains(where: { $0.lastPathComponent.hasPrefix(".quant-restore-") }) { break }
                try await Task.sleep(for: .milliseconds(1))
            }
            if observed == 0 {
                task.cancel()
                _ = await task.result
                throw QError("Could not observe the in-progress folder copy.")
            }
            if cancel {
                task.cancel()
            } else {
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: source.path)
            }
            switch await task.result {
            case .success:
                throw QError("An interrupted or changed copy was published.")
            case .failure(let error):
                try check(cancel ? error is CancellationError : error.localizedDescription.contains("source changed"),
                          "Unexpected interruption error: \(error)")
            }
            try check(try fm.contentsOfDirectory(atPath: destination.path).isEmpty, "A partial folder or staging data remained.")
            print("Restore: \(cancel ? "cancel" : "source change") after \(observed) entries, clean target in \(start.duration(to: clock.now)).")
        }
        let start = clock.now
        let restored = try await disk.recover(source, to: destination)
        try check(try fm.contentsOfDirectory(atPath: restored.path).count == count, "Missing batch files.")
        for i in 0..<count {
            let file = restored.appendingPathComponent("record-\(i)")
            try check(try Data(contentsOf: file) == payload(i), "Corrupt batch record \(i).")
            if i.isMultiple(of: 8) {
                for location in [source, restored] {
                    let attributes = try fm.attributesOfItem(atPath: location.appendingPathComponent("record-\(i)").path)
                    try check(attributes[.immutable] as? Bool == true, "A nested Finder lock was lost.")
                }
            }
        }
        print("Restore: all \(count) records restored and verified in \(start.duration(to: clock.now)).")
    }

    static func verifyResume(_ source: URL, destination: URL) async throws {
        let fm = FileManager.default
        let count = 128
        let missing: Set<Int> = [2, 6, 12, 19, 61, 96, 123]
        let existing = destination.appendingPathComponent("Settings.json")
        let sentinel = Data("Pre-existing copy".utf8)
        try sentinel.write(to: existing)
        func payload(_ i: Int) -> Data { Data("{\"record\": \(i)}".utf8) }
        var files = [URL]()
        for i in 0..<count {
            let folder = source.appendingPathComponent("Day-\(i)")
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = folder.appendingPathComponent("Settings.json")
            files.append(file)
            if !missing.contains(i) { try payload(i).write(to: file) }
        }
        let disk = RecoveryDisk()
        var batch = RecoveryBatch()
        batch.prepare(count: files.count)
        let started = ContinuousClock.now
        // Simulate stopping between entries. A separate test cancels during an active copy.
        while let i = batch.current, i < 75 {
            do { batch.record(.success(try await disk.recover(files[i], to: destination))) }
            catch { batch.record(.failure(error)) }
        }
        let before = batch.results.compactMap { try? $0.get() }
        try check(before.count == 70, "Expected 70 completed copies before the interruption.")
        batch.prepare(count: count)
        try check(batch.queue == missing.filter { $0 < 75 }.sorted() + Array(75..<count),
                  "Resume would repeat a successful copy or miss an unfinished item.")
        while let i = batch.current {
            do { batch.record(.success(try await disk.recover(files[i], to: destination))) }
            catch { batch.record(.failure(error)) }
        }
        let failures = batch.failures
        try check(failures == missing.sorted(), "Lost failure information while resuming.")
        let page1 = RecoveryPage(count: count, page: 0, failures: failures)
        let page2 = RecoveryPage(count: count, page: 1, failures: failures)
        try check(page1.indices == [2, 6, 12, 19, 61] && page2.indices == [96, 123],
                  "Failure pages no longer reference the correct source rows.")
        let last = RecoveryPage(count: count, page: RecoveryPage(count: count, page: 0).lastPage)
        try check(last.indices == [125, 126, 127] && page2.lastPage == 1 && RecoveryPage(count: 0, page: 2).indices.isEmpty,
                  "Replaced selection left invalid page indices.")

        // Another writer may use the next suggested name between attempts.
        let occupied = destination.appendingPathComponent("Settings (\(count - missing.count + 2)).json")
        try sentinel.write(to: occupied, options: .withoutOverwriting)
        for i in missing { try payload(i).write(to: files[i]) }
        batch.prepare(count: count)
        try check(batch.queue == missing.sorted(), "Retry included already restored entries.")
        while let i = batch.current {
            batch.record(.success(try await disk.recover(files[i], to: destination)))
        }
        let completed = try batch.results.map { try $0.get() }
        batch.prepare(count: count)
        try check(batch.current == nil && batch.queue.isEmpty && batch.results.count == count,
                  "Starting a completed job again would duplicate successful copies.")
        try check(Set(completed).count == count && Set(before).isSubset(of: Set(completed)), "Replaced successful copies.")
        try check(try fm.contentsOfDirectory(atPath: destination.path).count == count + 2, "Resume created duplicates.")
        for (i, url) in completed.enumerated() {
            try check(try Data(contentsOf: url) == payload(i), "Restored an incorrect numbered copy.")
        }
        for url in [existing, occupied] {
            try check(try Data(contentsOf: url) == sentinel, "An occupied number was overwritten.")
        }
        print("Restore: 128 same-named inputs, interrupted after 75, retried 7 failures, no duplicates in \(ContinuousClock.now - started).")
    }

    static func verifyDestinations(_ root: URL) async throws {
        let fm = FileManager.default
        let disk = RecoveryDisk()
        let backup = root.appendingPathComponent("Backup", isDirectory: true)
        let inside = backup.appendingPathComponent("Child", isDirectory: true)
        let linkedInside = root.appendingPathComponent("Redirected", isDirectory: true)
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        let file = root.appendingPathComponent("Note.txt")
        let missing = root.appendingPathComponent("Offline.txt")
        let trash = root.appendingPathComponent(".Trashes/501", isDirectory: true)
        let payload = Data("Synthetic text".utf8)
        try payload.write(to: file)
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedInside, withDestinationURL: inside)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)

        let package = root.appendingPathComponent("DoNotModify.app", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        let sources = RecoveryDropTarget.sources, target = RecoveryDropTarget.destination
        let website = URL(string: "https://example.invalid/backup")!
        let remote = URL(string: "file://example.invalid/remote")!
        try check(sources.accepts([file, backup]) && target.accepts([root]), "Local backup drop refused.")
        try check(!target.accepts([file, backup]), "Accepted two destinations.")
        for invalid in [[], [website], [remote], [file, website]] {
            try check(!sources.accepts(invalid) && !target.accepts(invalid), "Invalid Finder drop accepted.")
        }
        for folder in [file, package, inside, linkedInside, backup, downloads, trash] {
            try await rejects("Unsafe or unavailable destination accepted before batch copy.") {
                try await disk.checkDestination(folder, for: [file, backup])
            }
        }
        try check(try fm.contentsOfDirectory(atPath: package.path).isEmpty, "A dropped app was changed.")
        print("Restore: separate source and destination drops, single folder, mixed URLs, files and apps checked.")
        try check(!fm.fileExists(atPath: downloads.path), "Preflight created a destination without permission.")
        try check(try fm.contentsOfDirectory(atPath: inside.path).isEmpty, "Preflight modified a selected folder.")
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: downloads.path)
        if !fm.isWritableFile(atPath: downloads.path) {
            try await rejects("Read-only destination accepted.") {
                try await disk.checkDestination(downloads, for: [file])
            }
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: downloads.path)
        try await disk.checkDestination(downloads, for: [file, missing, backup])
        try check(try fm.contentsOfDirectory(atPath: downloads.path).isEmpty, "Validation wrote to the destination.")
        let copy = try await disk.recover(file, to: downloads)
        try check(try Data(contentsOf: file) == payload && Data(contentsOf: copy) == payload, "Lost source or copy data.")
        for (url, hint) in [(missing, "backup"), (trash.appendingPathComponent("Missing"), "Put Back")] {
            do {
                _ = try await disk.recover(url, to: downloads)
                throw QError("Copied an unavailable item.")
            } catch {
                try check(error.localizedDescription.contains(hint), "No recovery advice for an unavailable source.")
            }
        }
        print("Restore: mixed selections, redirected folders, writable destinations and source-specific guidance verified.")
    }

    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw QError("Pass a scratch folder.") }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent("RecoveryTests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { removeFixtures(root) }
        let disk = RecoveryDisk()
        func directory(_ relative: String) throws -> URL {
            let url = root.appendingPathComponent(relative, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        let library = try directory("Library")
        let app = try directory("Demo.app")
        let contents = try directory("Demo.app/Contents")
        let identifier = "org.example.Demo"
        let info = contents.appendingPathComponent("Info.plist")
        func writePlist(_ id: String, binary: String = "Demo", xml: Bool = false) throws {
            var values = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL",
                          "CFBundleExecutable": binary, "CFBundleVersion": "42"]
            if !xml { values["CFBundleShortVersionString"] = "1.5" }
            try PropertyListSerialization.data(fromPropertyList: values, format: xml ? .xml : .binary, options: 0)
                .write(to: info, options: .atomic)
        }
        try writePlist(identifier)
        let payload = Data("Synthetic data".utf8)
        let binary = try directory("Demo.app/Contents/MacOS").appendingPathComponent("Demo")
        let bytes = Data((0..<65537).map { UInt8(truncatingIfNeeded: $0 * 17 + 3) })
        try bytes.write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let resources = try directory("Demo.app/Contents/Resources/en.lproj")
        try payload.write(to: resources.appendingPathComponent("Example.strings"))
        let framework = try directory("Demo.app/Contents/Frameworks/Demo.framework/Versions/A")
        try bytes.write(to: framework.appendingPathComponent("Demo"))
        try fm.createSymbolicLink(atPath: framework.deletingLastPathComponent().appendingPathComponent("Current").path,
                                  withDestinationPath: "A")
        let support = try directory("Library/Application Support/" + identifier)
        try bytes.write(to: support.appendingPathComponent("Document"))
        let prefs = try directory("Library/Preferences").appendingPathComponent(identifier + ".plist")
        try payload.write(to: prefs)
        let state = try directory("Library/Saved Application State/" + identifier + ".savedState")
        try payload.write(to: state.appendingPathComponent("windows.plist"))
        _ = try directory("Library/Logs/" + identifier + ".other")
        let cache = try directory("Library/Caches").appendingPathComponent(identifier)
        try fm.createSymbolicLink(at: cache, withDestinationURL: support)
        try fm.createSymbolicLink(at: contents.appendingPathComponent("Linked"), withDestinationURL: support)
        let report = try await disk.inspect(app, library: library)
        try check(report.app.bundleID == identifier && report.app.version == "1.5", "Incorrect app metadata.")
        let total = try Data(contentsOf: info).count + 2 * bytes.count + payload.count
        let expected = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        try check(report.size == expected, "Incorrect app size or a followed link.")
        try check(report.matches.map(\.url.path) == [support.path, prefs.path, state.path], "Unexpected Library matches.")
        let matchSizes = [bytes, payload, payload].map { ByteCountFormatter.string(fromByteCount: Int64($0.count), countStyle: .file) }
        try check(report.matches.map(\.size) == matchSizes, "Incorrect Library sizes.")
        try check(report.restriction?.contains("/Applications") == true, "Missing app location restriction.")
        try await rejects("The location restriction was bypassed.") { try await disk.validateForTrash(report.app) }

        let libraryLink = root.appendingPathComponent("LibraryLink")
        try fm.createSymbolicLink(at: libraryLink, withDestinationURL: library)
        let linked = try await disk.inspect(app, library: libraryLink)
        try check(linked.matches.isEmpty, "Traversed a redirected Library root.")
        try Data(bytes.reversed()).write(to: binary, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try await requiresRescan(report.app, disk: disk)
        let newBinary = try await disk.inspect(app, library: library)
        try writePlist(identifier)
        try await requiresRescan(newBinary.app, disk: disk)
        try writePlist(identifier, xml: true)
        let xml = try await disk.inspect(app, library: library)
        try check(xml.app.version == "42", "XML bundle version fallback failed.")
        let old = root.appendingPathComponent("Old.app")
        try fm.moveItem(at: app, to: old)
        try fm.copyItem(at: old, to: app)
        try await requiresRescan(xml.app, disk: disk)
        let alias = root.appendingPathComponent("Alias.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: app)
        try await rejects("A symbolic link was accepted as an app.") { _ = try await disk.inspect(alias, library: library) }
        for id in ["../Preferences", "org..example", ".hidden", String(repeating: "a", count: 250) + ".app"] {
            try writePlist(id)
            let invalid = try await disk.inspect(app, library: library)
            try check(invalid.matches.isEmpty && invalid.restriction != nil, "Unsafe bundle identifier accepted.")
        }
        try fm.createSymbolicLink(at: binary.deletingLastPathComponent().appendingPathComponent("Alias"), withDestinationURL: binary)
        for name in ["Alias", "../Info.plist", "Missing"] {
            try writePlist(identifier, binary: name)
            let invalid = try await disk.inspect(app, library: library)
            try check(invalid.restriction?.contains("executable") == true, "An invalid executable was accepted.")
        }
        try writePlist("com.apple.Example")
        let apple = try await disk.inspect(app, library: library)
        try check(apple.restriction?.contains("protected") == true, "Missing Apple app protection.")
        try Data(repeating: 0, count: 2 * 1024 * 1024 + 1).write(to: info)
        try await rejects("Accepted oversized metadata.") { _ = try await disk.inspect(app, library: library) }
        try fm.removeItem(at: info)
        try fm.createSymbolicLink(at: info, withDestinationURL: old.appendingPathComponent("Contents/Info.plist"))
        try await rejects("Followed a linked plist.") { _ = try await disk.inspect(app, library: library) }
        print("App Inspector: binary/XML packages, \(total) logical bytes, three exact Library matches, stale and invalid bundles rejected.")

        let trash = try directory(".Trash")
        let item = trash.appendingPathComponent("Grüße.txt")
        let output = try directory("Output")
        let existing = output.appendingPathComponent(item.lastPathComponent)
        let link = output.appendingPathComponent("Grüße (2).txt")
        try payload.write(to: item)
        try Data("Keep".utf8).write(to: existing)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        async let copyA = RecoveryDisk().recover(item, to: output)
        async let copyB = RecoveryDisk().recover(item, to: output)
        let copies = try await [copyA, copyB]
        try check(Set(copies.map(\.lastPathComponent)) == ["Grüße (3).txt", "Grüße (4).txt"], "Name collision.")
        for file in copies + [item] {
            try check(try Data(contentsOf: file) == payload, "Incorrect copy contents.")
        }
        try check(try Data(contentsOf: existing) == Data("Keep".utf8), "Existing destination was modified.")
        try check(try fm.destinationOfSymbolicLink(atPath: link.path) == "missing", "Overwrote dangling link.")
        try await rejects("Restored into Trash.") { _ = try await disk.recover(item, to: trash) }
        try await rejects("Accepted an entire Trash folder.") { _ = try await disk.recover(trash, to: output) }
        try await rejects("Followed top-level link.") { _ = try await disk.recover(link, to: output) }
        let trashLink = root.appendingPathComponent("TrashLink")
        try fm.createSymbolicLink(at: trashLink, withDestinationURL: trash)
        try await rejects("Restored through a Trash alias.") { _ = try await disk.recover(item, to: trashLink) }
        let otherTrash = try directory(".Trashes/501")
        try await rejects("Accepted a volume's entire Trash.") { _ = try await disk.recover(otherTrash, to: output) }
        var remote = URLComponents(url: item, resolvingAgainstBaseURL: true)
        remote?.host = "fixture.invalid"
        guard let remoteFile = remote?.url else { throw QError("Invalid fixture URL.") }
        try await rejects("Treated a remote file URL as a local path.") { _ = try await disk.recover(remoteFile, to: output) }
        try await rejects("Accepted a file as destination.") { _ = try await disk.recover(item, to: existing) }
        let backup = try directory("Session")
        let nested = try directory("Session/Nested")
        try payload.write(to: nested.appendingPathComponent("Document"))
        let inside = root.appendingPathComponent("Inside")
        try fm.createSymbolicLink(at: inside, withDestinationURL: nested)
        try fm.createSymbolicLink(atPath: backup.appendingPathComponent("Link").path, withDestinationPath: "Nested")
        for location in [backup, nested, inside] {
            try await rejects("A recursive destination was accepted.") {
                _ = try await disk.recover(backup, to: location)
            }
        }
        let restored = try await disk.recover(backup, to: output)
        let another = try await disk.recover(backup, to: output)
        try check(another.lastPathComponent == "Session (2)", "An existing folder was replaced.")
        try check(try Data(contentsOf: restored.appendingPathComponent("Nested/Document")) == payload, "Missing nested file.")
        try check(try fm.destinationOfSymbolicLink(atPath: restored.appendingPathComponent("Link").path) == "Nested",
                  "Directory copy followed a nested symlink.")
        let longName = String(repeating: "x", count: 250) + ".txt"
        let long = trash.appendingPathComponent(longName)
        try payload.write(to: long)
        try payload.write(to: output.appendingPathComponent(longName))
        let numbered = try await disk.recover(long, to: output)
        try check(numbered.lastPathComponent.hasSuffix(" (2).txt"), "A long file name lost its extension.")
        let longExtension = "a." + String(repeating: "z", count: 252)
        let unusual = trash.appendingPathComponent(longExtension)
        try bytes.write(to: unusual)
        try payload.write(to: output.appendingPathComponent(longExtension))
        let renamed = try await disk.recover(unusual, to: output)
        try check(renamed.lastPathComponent.utf8.count <= 255 && renamed.lastPathComponent.hasSuffix(" (2)"),
                  "Long extension conflict not resolved.")
        try check(try Data(contentsOf: renamed) == bytes, "Incorrect copy after long extension conflict.")
        try await verifyMetadata(trash.appendingPathComponent("Locked.bin"), output: output, bytes: bytes, disk: disk)
        try await verifyBatch(directory("Archive"), destination: directory("Recovered archive"), disk: disk)
        try await verifyResume(directory("History"), destination: directory("Recovered history"))
        try await verifyDestinations(directory("Destination checks"))
        let incomplete = try directory("Unreadable")
        let hidden = incomplete.appendingPathComponent("Document")
        try payload.write(to: hidden)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: hidden.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hidden.path) }
        if !fm.isReadableFile(atPath: hidden.path) {
            try await rejects("A read failure was ignored.") { _ = try await disk.recover(incomplete, to: output) }
            try check(!fm.fileExists(atPath: output.appendingPathComponent("Unreadable").path),
                      "A failed copy left an incomplete folder.")
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await disk.recover(item, to: output)
        }
        do {
            _ = try await task.value
            throw QError("A cancelled operation published a copy.")
        } catch is CancellationError {}
        let remaining = try fm.contentsOfDirectory(atPath: output.path)
        try check(!remaining.contains { $0.hasPrefix(".quant-restore-") }, "Left staging data in the destination.")
        print("Recovery tests passed.")
    }
}
