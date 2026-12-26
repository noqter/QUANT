// Build with Sources/Shared.swift and Sources/FileTools.swift.
// Pass an existing scratch directory and, optionally, a local ffmpeg path for the video test.
import Foundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

@main
struct FileToolsTests {
    static let fm = FileManager.default

    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw QError("File tools test failed — \(message)") }
    }

    static func directory(_ root: URL, _ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func file(_ root: URL, _ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(name), options: .atomic)
    }

    static func verify(_ root: URL, _ name: String, _ expected: String) throws {
        let bytes = try Data(contentsOf: root.appendingPathComponent(name))
        try check(bytes == Data(expected.utf8), "Unexpected contents of \(name)")
    }

    static func disk(_ root: URL) throws {
        let dir = try directory(root, "map")
        let nested = try directory(try directory(dir, "big"), "nested")
        let other = try directory(dir, "other")
        try file(nested, "big #1%.bin", String(repeating: "A", count: 100))
        try file(other, "second", String(repeating: "B", count: 50))
        try file(dir, ".hidden", "hidden")
        try fm.createSymbolicLink(at: nested.appendingPathComponent("loop"), withDestinationURL: dir)
        for i in 1...23 { try file(dir, "item-\(i)", "X") }
        let tree = try QFTree.scan(dir)
        try check(tree.stats.files == 25 && tree.stats.skipped == 1, "Map counts")
        try check(tree.nodes[0].bytes == 173 && tree.stats.bytes == 173, "Nested size")
        let expected = nested.appendingPathComponent("big #1%.bin").resolvingSymlinksInPath()
        try check(tree.url(tree.largest[0]).resolvingSymlinksInPath() == expected, "Largest path")
        try check(tree.nodes[tree.nodes[0].children[0]].name == "big", "Large directories first")
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 200)
        let tiles = tree.tiles(in: bounds, at: 0)
        try check(tiles.count == 16 && tiles.last?.index == nil, "Small items are grouped")
        let sum = tiles.reduce(0.0) { $0 + $1.rect.width * $1.rect.height }
        try check(abs(sum - bounds.width * bounds.height) < 0.001, "Map covers its bounds")
        try check(abs(tiles[0].rect.width * tiles[0].rect.height / sum - 100.0 / 173) < 0.001, "Map proportions")
        try check(try QFTree.scan(dir, hidden: true).stats.bytes == 179, "Hidden file option")
        let alias = root.appendingPathComponent("selected-root-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: dir)
        try check(try QFTree.scan(alias).stats.bytes == 173, "Resolve only the chosen root")
        let empty = try directory(root, "empty")
        try check(try QFTree.scan(empty).tiles(in: bounds, at: 0).isEmpty, "Empty folder")
        print("Disk map passed")
    }

    static func largeMap(_ root: URL) throws {
        let dir = try directory(root, "Archive #57 – large")
        let outside = try directory(root, "Unrelated")
        try file(outside, "unrelated.bin", "This must never appear in the map.")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("outside"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("missing"),
                                  withDestinationURL: root.appendingPathComponent("not present"))
        try check(mkfifo(dir.appendingPathComponent("pipe").path, 0o600) == 0, "Create FIFO fixture")
        let count = 4_160 // Cross the largest-file list's compaction boundary.
        var sizes = [String: Int64]()
        for folder in 0..<32 {
            let parent = try directory(dir, "Group \(folder) %")
            var dest = parent
            for depth in 0..<(folder % 6) { dest = try directory(dest, "D📁-\(depth)") }
            for n in 1...130 {
                let size = folder * 130 + n
                let url = dest.appendingPathComponent("\(size) — résumé + #%.bin")
                try Data(repeating: UInt8(truncatingIfNeeded: size), count: size).write(to: url)
                sizes[parent.lastPathComponent, default: 0] += Int64(size)
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        let tree = try QFTree.scan(dir)
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        try check(tree.stats.files == count && tree.stats.skipped == 3, "Links and FIFO excluded")
        try check(tree.stats.bytes == Int64(count * (count + 1) / 2), "Large nested byte sum")
        let expected = Array((count - 199...count).reversed()).map(Int64.init)
        try check(tree.largest.map { tree.nodes[$0].bytes } == expected, "Top 200 after compaction")
        try check(tree.nodes[0].children.count == sizes.count, "All root children")
        for i in tree.nodes[0].children {
            try check(sizes[tree.nodes[i].name] == tree.nodes[i].bytes, "Subtree total")
        }
        for i in tree.nodes.indices where tree.nodes[i].folder {
            let children = tree.nodes[i].children
            try check(children.allSatisfy { tree.nodes[$0].parent == i }, "Parent links")
            let bytes = children.map { tree.nodes[$0].bytes }
            try check(bytes == bytes.sorted(by: >) && bytes.reduce(0, +) == tree.nodes[i].bytes,
                      "Children sorted and accounted for")
        }
        for index in tree.largest.prefix(3) {
            let data = try Data(contentsOf: tree.url(index))
            try check(data == Data(repeating: UInt8(truncatingIfNeeded: data.count), count: Int(tree.nodes[index].bytes)),
                      "Read back largest file by reconstructed path")
        }
        for bounds in [CGRect(x: 7, y: 9, width: 452, height: 75), CGRect(x: 0, y: 0, width: 90, height: 250)] {
            let tiles = tree.tiles(in: bounds, at: 0)
            for (i, tile) in tiles.enumerated() {
                let fraction = tile.rect.width * tile.rect.height / (bounds.width * bounds.height)
                try check(abs(fraction - CGFloat(tile.size) / CGFloat(tree.stats.bytes)) < 0.000001,
                          "Every tile has a proportional area")
                for other in tiles.prefix(i) {
                    let overlap = tile.rect.intersection(other.rect)
                    try check(overlap.isNull || overlap.width * overlap.height < 0.000001, "No overlapping tiles")
                }
            }
        }
        print("Disk map stress passed · \(count) files, \(tree.stats.bytes) bytes, top 200, \(ms) ms")
    }

    static func photo(_ url: URL, width: Int) throws {
        guard let ctx = CGContext(data: nil, width: width, height: 100, bitsPerComponent: 8, bytesPerRow: width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { throw QError("Context") }
        for x in 0..<width {
            ctx.setFillColor(gray: CGFloat(x) / CGFloat(width), alpha: 1)
            ctx.fill(CGRect(x: x, y: 0, width: 1, height: 100))
        }
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("PNG fixture") }
        CGImageDestinationAddImage(destination, image, nil)
        try check(CGImageDestinationFinalize(destination), "PNG creation")
    }

    static func duplicates(_ root: URL, ffmpeg: String?) async throws {
        let dir = try directory(root, "copies")
        let sub = try directory(dir, "sub")
        var data = Data(repeating: 42, count: 2_500_000)
        try data.write(to: dir.appendingPathComponent("first"))
        try data.write(to: sub.appendingPathComponent("second"))
        try data.write(to: dir.appendingPathComponent(".hidden"))
        data[data.count - 1] = 43
        try data.write(to: sub.appendingPathComponent("different"))
        try fm.linkItem(at: dir.appendingPathComponent("first"), to: dir.appendingPathComponent("hard-link"))
        try fm.createSymbolicLink(at: dir.appendingPathComponent("soft-link"),
                                  withDestinationURL: dir.appendingPathComponent("first"))
        try file(dir, "empty1", "")
        try file(dir, "empty2", "")
        try photo(dir.appendingPathComponent("small.png"), width: 100)
        try photo(sub.appendingPathComponent("large.png"), width: 200)
        let exact = try await QFDuplicates.scan(dir, similar: false)
        try check(exact.groups.count == 1 && exact.groups[0].files.count == 2, "Same-size, different final byte")
        try check(exact.extraBytes == 2_500_000, "Extra bytes without counting hard links")
        try check(exact.stats.skipped == 4, "Hard links, symlinks and empty files")
        let similar = try await QFDuplicates.scan(dir, hidden: true, similar: true)
        try check(similar.groups.count == 2 && similar.groups[0].files.count == 3, "Hidden copy")
        try check(!similar.groups[1].exact && similar.groups[1].files.count == 2, "Similar photos")
        print("Exact and similar photo checks passed")
        if let ffmpeg {
            let video = try directory(root, "video")
            for (name, width, seconds) in [("first", 128, 2), ("resized", 256, 2),
                                           ("longer", 128, 4), ("different-middle", 128, 2)] {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ffmpeg)
                var args = ["-nostdin", "-v", "error", "-filter_threads", "1", "-f", "lavfi", "-i",
                            "color=c=blue:s=\(width)x96:r=24:d=\(seconds)"]
                if name == "different-middle" {
                    args += ["-vf", "drawbox=x=0:y=0:w=iw:h=ih:c=white:t=fill:enable='between(t,0.65,1.35)'"]
                }
                process.arguments = args + ["-an", "-c:v", "libx264", "-threads", "1",
                                            video.appendingPathComponent("\(name).mp4").path]
                try process.run()
                process.waitUntilExit()
                try check(process.terminationStatus == 0, "Video creation")
            }
            let matches = try await QFDuplicates.scan(video, similar: true)
            try check(matches.groups.count == 1 && !matches.groups[0].exact, "Similar video")
            try check(matches.unreadableMedia == 0 && matches.stats.files == 4, "All clips were decoded")
            try check(Set(matches.groups[0].files.map { $0.url.lastPathComponent }) == ["first.mp4", "resized.mp4"],
                      "Exclude different duration and different middle frame")
            print("Similar video passed · four decoded clips, one resized pair")
        }
    }

    static func colorPhoto(_ url: URL, _ rgb: (CGFloat, CGFloat, CGFloat), width: Int = 80) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: width, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw QError("Color context") }
        ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: width))
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QError("Color photo") }
        CGImageDestinationAddImage(destination, image, nil)
        try check(CGImageDestinationFinalize(destination), "Color fixture")
    }

    static func comparisonEdges(_ root: URL) async throws {
        let photos = try directory(root, "Color and brightness")
        let red = photos.appendingPathComponent("red.png")
        try colorPhoto(red, (1, 0, 0))
        try colorPhoto(photos.appendingPathComponent("resized.png"), (0.98, 0.02, 0), width: 155)
        try colorPhoto(photos.appendingPathComponent("green.png"), (0, 0.58, 0))
        try colorPhoto(photos.appendingPathComponent("gray.png"), (0.5, 0.5, 0.5))
        try file(photos, "damaged.png", "Invalid image")
        let app = try directory(photos, "Package.app")
        try fm.copyItem(at: red, to: app.appendingPathComponent("bundled.png"))
        let report = try await QFDuplicates.scan(photos, similar: true)
        try check(report.stats.files == 5 && report.unreadableMedia == 1, "Skip bundles and report invalid images")
        try check(report.groups.count == 1 && !report.groups[0].exact, "One similar pair")
        let names = Set(report.groups[0].files.map { $0.url.lastPathComponent })
        try check(names == ["red.png", "resized.png"], "Reject same-brightness photos with different colors")

        let race = try directory(root, "Changed before hash")
        try file(race, "original.bin", "same")
        try file(race, "other.bin", "same")
        let replaced = race.appendingPathComponent("other.bin")
        let saved = root.appendingPathComponent("preserved.bin")
        let changed = try await QFDuplicates.scan(race, similar: false) { status in
            if status.hasPrefix("Comparing contents") {
                try? fm.moveItem(at: replaced, to: saved)
                try? fm.createSymbolicLink(at: replaced, withDestinationURL: saved)
            }
        }
        try verify(root, "preserved.bin", "same")
        try check(changed.groups.isEmpty && changed.stats.skipped == 1, "No link following during comparison")
        print("Color, corrupt media, package exclusion and mid-scan link change passed")
    }

    static func sorter(_ root: URL) async throws {
        let dir = try directory(root, "sort")
        let redirect = try directory(root, "redirect")
        let music = try directory(dir, "Music")
        try file(music, "track.mp3", "original")
        try file(dir, "track.mp3", "copy")
        try file(dir, "report.pdf", "work")
        try file(dir, "later.pdf", "prevent replacement")
        try file(dir, "image.JPG", "photo")
        try file(dir, "screenshot 1.PNG", "capture")
        try file(dir, "clip.mp4", "clip")
        try file(dir, "archive.zip", "archive")
        try file(dir, "changed.txt", "before")
        try file(dir, ".hidden.jpg", "hidden")
        try file(dir, "ignored.crdownload", "partial")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("Videos"), withDestinationURL: redirect)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link.txt"), withDestinationURL: music)
        do {
            _ = try QFSorter.preview(dir, rules: [QFRule(folder: "../escape", extensions: "jpg")])
            throw QError("Path traversal accepted.")
        } catch let error as QError { try check(error.message.contains("visible folder"), "Rule validation") }
        try check(!QFSorter.validFolder("Example.app"), "Do not move files into app bundles")
        let preview = try QFSorter.preview(dir, rules: QFRule.defaults)
        try check(preview.batch.moves.count == 8 && preview.available.count == 6, "Preview and exclusions")
        try check(Set(preview.conflicts.map(\.name)) == ["clip.mp4", "track.mp3"], "Review blocked files only")
        try check(preview.availableNames == Set(preview.available.map(\.name)), "Cached selection")
        try check(preview.selection(preview.availableNames).moves.map(\.name) == preview.available.map(\.name),
                  "Select all excludes conflicts and preserves order")
        try check(preview.blocked["clip.mp4"] != nil && preview.blocked["track.mp3"] != nil, "Conflict and link")
        try check(!fm.fileExists(atPath: dir.appendingPathComponent("Photos").path), "Read-only preview")
        let historyURL = root.appendingPathComponent("undo/records.json")
        let history = QFHistory(file: historyURL)
        let documents = try directory(dir, "Documents")
        try file(documents, "later.pdf", "new occupant")
        try file(dir, "changed.txt", "changed after preview")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("Archives"), withDestinationURL: redirect)
        let selected = preview.selection(Set(preview.batch.moves.map(\.name)))
        let report = try await history.apply(selected, undo: false)
        try check(report.completed == 3 && report.failed == 3, "Guarded move count")
        try verify(dir, "changed.txt", "changed after preview")
        try verify(dir, "archive.zip", "archive")
        try verify(documents, "later.pdf", "new occupant")
        try verify(dir, "later.pdf", "prevent replacement")
        try verify(music, "track.mp3", "original")
        try verify(dir, "Documents/report.pdf", "work")
        try verify(dir, "Photos/image.JPG", "photo")
        try verify(dir, "Screenshots/screenshot 1.PNG", "capture")
        try check(try fm.contentsOfDirectory(atPath: redirect.path).isEmpty, "No redirected writes")
        let reopened = QFHistory(file: historyURL)
        let saved = try await reopened.load()
        try check(saved.count == 1 && saved[0].moves.count == 3, "Persistent undo")
        try file(dir, "report.pdf", "new occupant")
        let undone = try await reopened.apply(saved[0], undo: true)
        try check(undone.completed == 2 && undone.failed == 1, "Undo refuses conflict")
        try verify(dir, "image.JPG", "photo")
        try verify(dir, "screenshot 1.PNG", "capture")
        try verify(dir, "report.pdf", "new occupant")
        try fm.moveItem(at: dir.appendingPathComponent("report.pdf"), to: dir.appendingPathComponent("backup.pdf"))
        let retry = try await reopened.apply(saved[0], undo: true)
        try check(retry.completed == 1 && retry.failed == 0, "Retry partial undo")
        try verify(dir, "report.pdf", "work")
        try check(try await reopened.load().isEmpty, "Undo history clears")
        print("Preview, guarded move, restart, conflict and undo passed")
    }

    static func interruption(_ root: URL) async throws {
        let dir = try directory(root, "interrupt")
        let service = QFHistory(file: root.appendingPathComponent("interrupt-undo/records.json"))
        for i in 0..<18 { try file(dir, "text-\(i).txt", "Text \(i)") }
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try QFTree.scan(dir)
        }
        do {
            _ = try await cancelled.value
            throw QError("Cancelled scan completed.")
        } catch is CancellationError {}
        let batch = try QFSorter.preview(dir, rules: QFRule.defaults).batch
        let partial = Task.detached {
            try await service.apply(batch, undo: false) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let report = try await partial.value
        try check(report.cancelled && report.completed == 1, "Stop after in-flight move")
        let records = try await service.load()
        try check(records.count == 1 && records[0].moves.count == 1, "Only completed moves are logged")
        let original = root.appendingPathComponent("original")
        try fm.moveItem(at: dir, to: original)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        do {
            _ = try await service.apply(records[0], undo: true)
            throw QError("Replacement directory accepted.")
        } catch let error as QError {
            try check(error.message.contains("original folder"), "Reject a changed root")
        }
        try fm.moveItem(at: dir, to: root.appendingPathComponent("replacement"))
        try fm.moveItem(at: original, to: dir)
        _ = try await service.apply(records[0], undo: true)
        for i in 0..<18 { try verify(dir, "text-\(i).txt", "Text \(i)") }
        print("Cancellation, partial undo and root identity checks passed")
    }

    static func customRules(_ root: URL) async throws {
        let dir = try directory(root, "Sort selection")
        let originals = ["Invoice #5 A.PDF": "invoice", "Steuer % März.csv": "tax", "Résumé.pdf": "CV",
                         "Document": "plain", "Still downloading.partial": "partial", ".secret.csv": "hidden"]
        for (name, value) in originals { try file(dir, name, value) }
        let rules = [
            QFRule(enabled: false, folder: "Disabled", extensions: "*"),
            QFRule(folder: "Tax 2026", extensions: "*.pdf ; .CSV", contains: "INVOICE, steuer"),
            QFRule(folder: "Other", extensions: "pdf csv"),
            QFRule(folder: "Catch all", extensions: "*")
        ]
        let preview = try QFSorter.preview(dir, rules: rules)
        let destinations = Dictionary(uniqueKeysWithValues: preview.available.map { ($0.name, $0.folder) })
        try check(destinations == ["Invoice #5 A.PDF": "Tax 2026", "Steuer % März.csv": "Tax 2026",
                                   "Résumé.pdf": "Other", "Document": "Catch all"], "Rule order and filters")
        let chosen = preview.selection(["Invoice #5 A.PDF", "Résumé.pdf", ".secret.csv"])
        let broken = root.appendingPathComponent("invalid.json")
        try file(root, "invalid.json", "{truncated")
        let badHistory = QFHistory(file: broken)
        do {
            _ = try await badHistory.apply(chosen, undo: false)
            throw QError("Corrupt journal was overwritten.")
        } catch let error as QError { try check(error.message.contains("undo history"), "Corrupt journal refused") }
        try verify(root, "invalid.json", "{truncated")
        for (name, value) in originals { try verify(dir, name, value) }
        let log = QFHistory(file: root.appendingPathComponent("selection/records.json"))
        let report = try await log.apply(chosen, undo: false)
        try check(report.completed == 2 && report.failed == 0, "Move only selected files")
        try verify(dir, "Steuer % März.csv", "tax")
        try verify(dir, "Document", "plain")
        let tax = dir.appendingPathComponent("Tax 2026")
        let relocated = root.appendingPathComponent("outside-of-selection")
        try fm.moveItem(at: tax, to: relocated)
        try fm.createSymbolicLink(at: tax, withDestinationURL: relocated)
        let refused = try await log.apply(chosen, undo: true)
        try check(refused.completed == 1 && refused.failed == 1, "Undo refuses a symlink to the original folder")
        try verify(relocated, "Invoice #5 A.PDF", "invoice")
        try verify(dir, "Résumé.pdf", "CV")
        try fm.moveItem(at: tax, to: root.appendingPathComponent("retired-link"))
        try fm.moveItem(at: relocated, to: tax)
        try check(try await log.apply(chosen, undo: true).completed == 1, "Retry after removing link")
        for (name, value) in originals { try verify(dir, name, value) }
        print("Custom rules, selection, malformed history and redirected undo passed")
    }

    static func sameLengthChanges(_ root: URL) async throws {
        let dir = try directory(root, "Same-size edits")
        let name = "revised.txt"
        let source = dir.appendingPathComponent(name)
        let dest = dir.appendingPathComponent("Documents").appendingPathComponent(name)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        func write(_ value: String, to url: URL) throws {
            try Data(value.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        try write("before", to: source)
        let history = QFHistory(file: root.appendingPathComponent("changes/records.json"))
        let preview = try QFSorter.preview(dir, rules: QFRule.defaults)
        try write("edited", to: source)
        let refused = try await history.apply(preview.batch, undo: false)
        try check(refused.failed == 1 && refused.completed == 0, "Detect same-size edits after preview")
        try verify(dir, name, "edited")
        let current = try QFSorter.preview(dir, rules: QFRule.defaults)
        try check(try await history.apply(current.batch, undo: false).completed == 1, "Refreshed preview can move")
        try write("update", to: dest)
        let undo = try await history.apply(current.batch, undo: true)
        try check(undo.completed == 0 && undo.failed == 1, "Detect same-size edits before undo")
        try verify(dir, "Documents/" + name, "update")
        try check(!fm.fileExists(atPath: source.path), "Changed destination stays put")
        print("Same-length in-place edits with preserved modification dates refused on move and undo")
    }

    // Terminate a separate fixture process during the real operation, before
    // normal cancellation can compact the on-disk undo log.
    static func interruptedChild(_ root: URL) async throws {
        guard root.lastPathComponent.hasPrefix("FileTools-") else { throw QError("Expected fixture root") }
        let stage = try directory(root, "Restart")
        let dir = try directory(stage, "Files")
        for n in 0..<23 { try file(dir, "\(n).txt", "Payload \(n)") }
        let batch = try QFSorter.preview(dir, rules: QFRule.defaults).batch
        let history = QFHistory(file: stage.appendingPathComponent("undo.json"))
        _ = try await history.apply(batch, undo: false) { _ in
            if fm.fileExists(atPath: dir.appendingPathComponent("Documents/0.txt").path) { _exit(42) }
        }
        throw QError("Fixture process missed the interruption point")
    }

    static func restart(_ root: URL) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["--interrupt-fixture", root.path]
        try process.run()
        process.waitUntilExit()
        try check(process.terminationStatus == 42, "Abrupt fixture exit")
        let stage = root.appendingPathComponent("Restart")
        let dir = stage.appendingPathComponent("Files")
        let moved = try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("Documents").path).count
        try check(moved > 0 && moved < 23, "A partial move is on disk")
        let history = QFHistory(file: stage.appendingPathComponent("undo.json"))
        let saved = try await history.load()
        try check(saved.count == 1, "Undo plan survived process exit")
        let restored = try await history.apply(saved[0], undo: true)
        for n in 0..<23 { try verify(dir, "\(n).txt", "Payload \(n)") }
        try check(try await history.load().isEmpty, "Recovery log clears after restart")
        try check(restored.completed == moved && restored.alreadyInPlace == 23 - moved && restored.failed == 0,
                  "Count only actual restored files")
        print("Process exit and restart passed · \(moved) moved, \(restored.completed) restored, \(restored.alreadyInPlace) already in place, all 23 payloads verified")
    }

    static func browsing(_ root: URL) async throws {
        // Simulate back-to-back progress updates without assuming a device speed.
        let gate = QFProgressGate()
        try check(gate.accepts("Scanning · 256 items", at: 1), "First progress update")
        for i in 1...100 {
            try check(!gate.accepts("Scanning · \(i) items", at: 1.01), "Coalesce progress burst")
        }
        try check(gate.accepts("Comparing contents · 1 of 500 files", at: 1.02), "New phase is immediate")
        try check(gate.accepts("Comparing contents · 321 of 500 files", at: 1.15), "Later progress is visible")
        let last = QFPageWindow(count: 4_002, size: 4, page: 1_001)
        try check(last.pages == 1_001 && last.range == 4_000..<4_002, "Jump straight to last page")
        try check(QFPageWindow(count: 7, size: 4, page: 500).range == 4..<7, "Clamp after filtering")
        try check(QFPageWindow(count: 12, size: 4, page: 0).range == 0..<4, "Clamp before first page")
        try check(QFPageWindow(count: 0, size: 4, page: 1).range.isEmpty, "Empty result page")

        let dir = try directory(root, "Find among copies")
        for i in 0..<384 {
            let name = i == 383 ? "z-Project #383.txt" : "member-\(i).txt"
            try Data(repeating: UInt8(i % 8), count: 4096).write(to: dir.appendingPathComponent(name))
        }
        let all = try await QFDuplicates.scan(dir, similar: false)
        try check(all.groups.count == 8 && all.extraBytes == 376 * 4096, "Repeated content groups")
        let paths = all.groups.map { $0.files[0].url.path }
        try check(paths == paths.sorted(), "Equal-size groups preserve path order across scans")
        let hits = try await all.matchingGroups("  PROJECT #383 ")
        try check(hits.count == 1 && hits[0].files.count == 48, "Keep complete matching group")
        try check(hits[0].files[0].url.lastPathComponent == "z-Project #383.txt", "Matched member first")
        try check(try await all.matchingGroups("absent").isEmpty, "Empty query result")
        try check(try await all.matchingGroups("   ").count == 8, "Reset search")

        for phase in ["Scanning", "Comparing contents", "Checking"] {
            let operation = Task.detached {
                let cancel: QFProgress = { text in
                    if text.hasPrefix(phase) { withUnsafeCurrentTask { $0?.cancel() } }
                }
                switch phase {
                case "Scanning": _ = try QFTree.scan(dir, progress: cancel)
                case "Comparing contents": _ = try await QFDuplicates.scan(dir, similar: false, progress: cancel)
                default: _ = try QFSorter.preview(dir, rules: QFRule.defaults, progress: cancel)
                }
            }
            do {
                try await operation.value
                throw QError("Cancelled \(phase) delivered a result.")
            } catch is CancellationError {}
        }
        try check(try fm.contentsOfDirectory(atPath: dir.path).count == 384, "Cancellation kept original files")
        print("Burst progress, page jumps, 384-file search and mid-operation cancellation passed")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        if args.count == 3 && args[1] == "--interrupt-fixture" {
            try await interruptedChild(URL(fileURLWithPath: args[2], isDirectory: true))
            return
        }
        guard args.count == 2 || args.count == 3 else { throw QError("Pass a scratch directory and optional ffmpeg path.") }
        let scratch = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath()
        let root = try directory(scratch, "FileTools-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try disk(root)
        try largeMap(root)
        try await duplicates(root, ffmpeg: args.count == 3 ? args[2] : nil)
        try await sorter(root)
        try await interruption(root)
        try await customRules(root)
        try await restart(root)
        try await comparisonEdges(root)
        try await sameLengthChanges(root)
        try await browsing(root)
    }
}
