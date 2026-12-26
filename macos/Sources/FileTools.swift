import SwiftUI
import CryptoKit
import Darwin
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
import os

// MARK: - Shared folder walk

private func qfSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func qfCount(_ count: Int, _ noun: String = "file") -> String {
    "\(count.formatted()) \(noun)\(count == 1 ? "" : "s")"
}

typealias QFProgress = @Sendable (String) -> Void

// Keep progress publishing independent of file count. Always publish the
// first update of a new scan phase, even when two phases are close together.
struct QFProgressGate: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (phase: "", last: -Double.infinity))

    func accepts(_ value: String, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        let phase = value.prefix { $0 != "·" }
        return state.withLock { state in
            guard state.phase != phase || now - state.last >= 0.1 else { return false }
            state = (String(phase), now)
            return true
        }
    }
}

struct QFIdentity: Codable, Hashable {
    let volume: dev_t
    let inode: ino_t

    init(_ info: stat) {
        volume = info.st_dev
        inode = info.st_ino
    }
}

struct QFStamp: Codable, Equatable {
    struct Revision: Codable, Equatable {
        let seconds: Int
        let nanoseconds: Int
    }

    let identity: QFIdentity
    let size: Int64
    let modified: Int
    let nanoseconds: Int
    // Older undo records do not have a change time.
    var revision: Revision?

    init(_ info: stat) {
        identity = QFIdentity(info)
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        revision = Revision(seconds: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec)
    }

    func matches(_ info: stat, checkRevision: Bool = true) -> Bool {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0 else { return false }
        let current = QFStamp(info)
        return current.identity == identity && current.size == size
            && current.modified == modified && current.nanoseconds == nanoseconds
            && (!checkRevision || revision == nil || revision == current.revision)
    }
}

private func qfSystemError(_ name: String, _ code: Int32 = errno) -> QError {
    QError("\(name) — \(String(cString: strerror(code)))")
}

// URL.resolvingSymlinksInPath() can spell /private/var as /var again.
// Resolve only the chosen root. Never re-resolve entries or saved move paths.
private func qfCanonicalRoot(_ selected: URL) throws -> URL {
    guard selected.isFileURL, selected.path.hasPrefix("/") else { throw QError("Choose a local folder.") }
    guard let path = realpath(selected.path, nil) else { throw qfSystemError(selected.lastPathComponent) }
    defer { free(path) }
    return URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
}

private func qfOpenRoot(_ root: URL) throws -> (fd: Int32, identity: QFIdentity) {
    guard root.isFileURL, root.path.hasPrefix("/") else { throw QError("Choose a local folder.") }
    let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard fd >= 0 else { throw qfSystemError(root.lastPathComponent) }
    var info = stat()
    guard fstat(fd, &info) == 0 else {
        let error = qfSystemError(root.lastPathComponent)
        close(fd)
        throw error
    }
    return (fd, QFIdentity(info))
}

struct QFStats {
    var files = 0
    var skipped = 0
    var bytes: Int64 = 0
}

private enum QFWalk {
    // Foundation reports levels starting at one. Never follow links or cross a mount.
    static func scan(_ root: URL, hidden: Bool, disk: Bool, progress: QFProgress,
                     accept: (URL, stat, Int) -> Bool) throws -> QFStats {
        let handle = try qfOpenRoot(root)
        defer { close(handle.fd) }
        var options: FileManager.DirectoryEnumerationOptions = hidden ? [] : [.skipsHiddenFiles]
        if !disk { options.insert(.skipsPackageDescendants) }
        var errors = 0
        guard let iterator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [], options: options,
            errorHandler: { _, _ in errors += 1; return true }
        ) else { throw QError("This folder could not be read.") }

        var stats = QFStats()
        var hardLinks = Set<QFIdentity>()
        var count = 0
        while let url = autoreleasepool(invoking: { iterator.nextObject() as? URL }) {
            try Task.checkCancellation()
            count += 1
            if count % 256 == 0 { progress("Scanning · \(count.formatted()) items") }
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                stats.skipped += 1
                iterator.skipDescendants()
                continue
            }
            let isFolder = info.st_mode & S_IFMT == S_IFDIR
            guard info.st_dev == handle.identity.volume,
                  info.st_flags & UInt32(SF_DATALESS) == 0,
                  isFolder || info.st_mode & S_IFMT == S_IFREG else {
                if isFolder { iterator.skipDescendants() }
                stats.skipped += 1
                continue
            }
            if !disk && !isFolder {
                guard info.st_size > 0,
                      info.st_nlink <= 1 || hardLinks.insert(QFIdentity(info)).inserted else {
                    stats.skipped += 1
                    continue
                }
            }
            guard accept(url, info, iterator.level) else {
                if isFolder { iterator.skipDescendants() }
                stats.skipped += 1
                continue
            }
            if !isFolder {
                guard info.st_size >= 0, info.st_size <= Int64.max - stats.bytes else {
                    throw QError("This folder is too large to measure. Choose a smaller folder.")
                }
                stats.files += 1
                stats.bytes += info.st_size
            }
        }
        try Task.checkCancellation()
        stats.skipped += errors
        return stats
    }
}

// MARK: - Disk map

struct QFTree {
    struct Node {
        let name: String
        let folder: Bool
        let parent: Int
        var bytes: Int64
        var children: [Int] = []
    }

    let id = UUID()
    let root: URL
    let nodes: [Node]
    let largest: [Int]
    let stats: QFStats

    func url(_ index: Int) -> URL {
        var path = [String]()
        var current = index
        while current != 0 {
            path.append(nodes[current].name)
            current = nodes[current].parent
        }
        return path.reversed().reduce(root) { $0.appendingPathComponent($1, isDirectory: false) }
    }

    static func scan(_ selected: URL, hidden: Bool = false, progress: QFProgress = { _ in }) throws -> QFTree {
        let root = try qfCanonicalRoot(selected)
        var nodes = [Node(name: root.lastPathComponent, folder: true, parent: 0, bytes: 0)]
        var ancestors = [0]
        var largest = [Int]()
        let stats = try QFWalk.scan(root, hidden: hidden, disk: true, progress: progress) { url, info, level in
            guard level > 0, level <= ancestors.count else { return false }
            let parent = ancestors[level - 1]
            let folder = info.st_mode & S_IFMT == S_IFDIR
            let index = nodes.count
            nodes.append(Node(name: url.lastPathComponent, folder: folder,
                              parent: parent, bytes: folder ? 0 : info.st_size))
            nodes[parent].children.append(index)
            if folder {
                ancestors.removeLast(ancestors.count - level)
                ancestors.append(index)
            } else {
                largest.append(index)
                // Bound the extra storage needed for the largest-files view.
                if largest.count == 4096 {
                    largest.sort { nodes[$0].bytes > nodes[$1].bytes }
                    largest.removeLast(largest.count - 200)
                }
            }
            return true
        }
        progress("Building the map…")
        for index in nodes.indices.reversed() {
            if index % 512 == 0 { try Task.checkCancellation() }
            if nodes[index].children.count > 1 {
                let sorted = nodes[index].children.sorted { nodes[$0].bytes > nodes[$1].bytes }
                nodes[index].children = sorted
            }
            if index > 0 {
                let parent = nodes[index].parent
                let size = nodes[index].bytes
                nodes[parent].bytes += size
            }
        }
        largest.sort { nodes[$0].bytes > nodes[$1].bytes }
        return QFTree(root: root, nodes: nodes, largest: Array(largest.prefix(200)), stats: stats)
    }

    struct Tile: Identifiable {
        let id: Int
        let index: Int?
        let size: Int64
        let rect: CGRect
    }

    // Bisect the longer edge in proportion to the logical sizes of both partitions.
    func tiles(in bounds: CGRect, at folder: Int) -> [Tile] {
        let node = nodes[folder]
        guard node.bytes > 0, bounds.width > 0, bounds.height > 0 else { return [] }
        var items: [(index: Int?, size: Int64)] = node.children.prefix(15).compactMap {
            nodes[$0].bytes > 0 ? ($0, nodes[$0].bytes) : nil
        }
        let other = node.bytes - items.reduce(0) { $0 + $1.size }
        if other > 0 { items.append((nil, other)) }
        var tiles = [Tile]()
        func split(_ range: Range<Int>, _ total: Int64, _ rect: CGRect) {
            if range.count == 1 {
                let item = items[range.lowerBound]
                tiles.append(Tile(id: range.lowerBound, index: item.index, size: item.size, rect: rect))
                return
            }
            var first: Int64 = 0
            var middle = range.lowerBound
            let half = Double(total) / 2
            while middle < range.upperBound - 1 {
                let next = first + items[middle].size
                if middle > range.lowerBound, abs(Double(next) - half) >= abs(Double(first) - half) { break }
                first = next
                middle += 1
            }
            let vertical = rect.width >= rect.height
            let amount = (vertical ? rect.width : rect.height) * CGFloat(first) / CGFloat(total)
            let parts = rect.divided(atDistance: amount, from: vertical ? .minXEdge : .minYEdge)
            split(range.lowerBound..<middle, first, parts.slice)
            split(middle..<range.upperBound, total - first, parts.remainder)
        }
        split(items.indices, node.bytes, bounds)
        return tiles
    }
}

// MARK: - Duplicate finder

struct QFDuplicates {
    struct Entry {
        let url: URL
        let stamp: QFStamp

        func digest() throws -> SHA256.Digest {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw qfSystemError(url.lastPathComponent) }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, stamp.matches(info) else {
                throw QError("This file changed during the scan.")
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var remaining = stamp.size
            var hash = SHA256()
            while remaining > 0 {
                try Task.checkCancellation()
                let count = Int(min(remaining, 1_048_576))
                guard let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: count) }),
                      !chunk.isEmpty else { throw QError("Could not read the entire file.") }
                hash.update(data: chunk)
                remaining -= Int64(chunk.count)
            }
            guard fstat(fd, &info) == 0, stamp.matches(info) else {
                throw QError("This file changed during the scan.")
            }
            return hash.finalize()
        }

        var media: Bool {
            let ext = url.pathExtension.lowercased()
            return QFPrint.photos.contains(ext) || QFPrint.videos.contains(ext)
        }
    }

    struct Group {
        let exact: Bool
        var files: [Entry]
    }

    let id = UUID()
    var groups = [Group]()
    var stats = QFStats()
    var unreadableMedia = 0
    var extraBytes: Int64 = 0

    // Keep every sibling in a matching group for comparison, but put the
    // matching names on its first page, even for large groups.
    func matchingGroups(_ query: String) async throws -> [Group] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return groups }
        try Task.checkCancellation()
        let job = Task.detached(priority: .userInitiated) { [groups] in
            var matches = [Group]()
            for group in groups {
                var hits = [Entry]()
                var rest = [Entry]()
                for file in group.files {
                    try Task.checkCancellation()
                    if file.url.lastPathComponent.localizedStandardContains(term) { hits.append(file) }
                    else { rest.append(file) }
                }
                if !hits.isEmpty { matches.append(Group(exact: group.exact, files: hits + rest)) }
            }
            return matches
        }
        return try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }

    static func scan(_ selected: URL, hidden: Bool = false, similar: Bool,
                     progress: QFProgress = { _ in }) async throws -> QFDuplicates {
        let root = try qfCanonicalRoot(selected)
        var result = QFDuplicates()
        var sizes = [Int64: [Entry]]()
        result.stats = try QFWalk.scan(root, hidden: hidden, disk: false, progress: progress) { url, info, _ in
            if info.st_mode & S_IFMT == S_IFREG {
                sizes[info.st_size, default: []].append(Entry(url: url, stamp: QFStamp(info)))
            }
            return true
        }

        var visual = [Entry]()
        var checked = 0
        let candidates = sizes.values.reduce(0) { $0 + ($1.count > 1 ? $1.count : 0) }
        for size in sizes.keys.sorted(by: >) {
            try Task.checkCancellation()
            guard let entries = sizes.removeValue(forKey: size) else { continue }
            if entries.count == 1 {
                if similar && entries[0].media { visual.append(entries[0]) }
                continue
            }
            var hashes = [SHA256.Digest: [Entry]]()
            for item in entries {
                try Task.checkCancellation()
                checked += 1
                if checked % 32 == 1 || size > 1_048_576 {
                    progress("Comparing contents · \(checked.formatted()) of \(candidates.formatted()) files")
                }
                do {
                    let digest = try item.digest()
                    hashes[digest, default: []].append(item)
                } catch is CancellationError { throw CancellationError() }
                catch { result.stats.skipped += 1 }
            }
            // Dictionary iteration changes between scans. Preserve the size
            // ranking and use each group's first path as a stable tiebreaker
            // for paging and for choosing visual comparison representatives.
            var ordered = [(path: String, files: [Entry])]()
            for bucket in hashes.values {
                try Task.checkCancellation()
                guard bucket.count > 1 || (similar && bucket[0].media) else { continue }
                let files = bucket.sorted { $0.url.path < $1.url.path }
                ordered.append((files[0].url.path, files))
            }
            ordered.sort { $0.path < $1.path }
            for (_, files) in ordered {
                try Task.checkCancellation()
                if files.count > 1 {
                    result.extraBytes += Int64(files.count - 1) * size
                    result.groups.append(Group(exact: true, files: files))
                }
                if similar, let file = files.first(where: { $0.media }) { visual.append(file) }
            }
        }

        // Represent each exact group only once when looking for visual similarities.
        var prints = [QFPrint]()
        var groups = [Group]()
        for (index, item) in visual.enumerated() {
            try Task.checkCancellation()
            if index % 8 == 0 || QFPrint.videos.contains(item.url.pathExtension.lowercased()) {
                progress("Comparing images and video · \(index + 1) of \(visual.count)")
            }
            do {
                let key = try await QFPrint.read(item)
                if let match = prints.firstIndex(where: { $0.similar(to: key) }) {
                    groups[match].files.append(item)
                } else {
                    prints.append(key)
                    groups.append(Group(exact: false, files: [item]))
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.unreadableMedia += 1 }
        }
        try Task.checkCancellation()
        result.groups += groups.filter { $0.files.count > 1 }
        return result
    }
}

private struct QFPrint {
    static let photos: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "bmp", "tiff", "tif", "webp", "avif"]
    static let videos: Set<String> = ["mov", "mp4", "m4v"]
    var duration = 0.0
    struct Frame {
        let edges: UInt64
        let rgba: [UInt8]

        func similar(to other: Frame) -> Bool {
            guard (edges ^ other.edges).nonzeroBitCount <= 8 else { return false }
            // Check each frame independently. Equal brightness alone can make
            // completely different colours look identical to the edge hash.
            var delta = 0
            for i in rgba.indices {
                delta += abs(Int(rgba[i]) - Int(other.rgba[i]))
                if delta > rgba.count * 13 { return false }
            }
            return true
        }
    }

    var frames = [Frame]()

    mutating func add(_ image: CGImage) throws {
        var rgba = [UInt8](repeating: 0, count: 9 * 8 * 4)
        try rgba.withUnsafeMutableBytes { raw in
            let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: 9, height: 8,
                                          bitsPerComponent: 8, bytesPerRow: 9 * 4,
                                          space: space, bitmapInfo: layout) else {
                throw QError("Could not sample this image.")
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
        }
        let luminance = stride(from: 0, to: rgba.count, by: 4).map { i in
            (54 * Int(rgba[i]) + 183 * Int(rgba[i + 1]) + 19 * Int(rgba[i + 2])) >> 8
        }
        var hash: UInt64 = 0
        for row in 0..<8 {
            for column in 0..<8 {
                let index = row * 9 + column
                hash = (hash << 1) | (luminance[index] > luminance[index + 1] ? 1 : 0)
            }
        }
        frames.append(Frame(edges: hash, rgba: rgba))
    }

    func similar(to other: QFPrint) -> Bool {
        frames.count == other.frames.count && abs(duration - other.duration) <= 0.6
            && zip(frames, other.frames).allSatisfy { $0.similar(to: $1) }
    }

    static func read(_ entry: QFDuplicates.Entry) async throws -> QFPrint {
        let url = entry.url
        var info = stat()
        guard lstat(url.path, &info) == 0, entry.stamp.matches(info) else { throw QError("File changed.") }
        var key = QFPrint()
        if videos.contains(url.pathExtension.lowercased()) {
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            let seconds = try await asset.load(.duration).seconds
            guard seconds.isFinite, seconds > 0 else { throw QError("Missing video duration.") }
            key.duration = seconds
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 128, height: 128)
            let tolerance = CMTime(seconds: min(0.2, seconds / 20), preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            for fraction in [0.16, 0.50, 0.84] {
                try Task.checkCancellation()
                let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
                let frame = try await generator.image(at: time)
                try key.add(frame.image)
            }
        } else {
            try autoreleasepool {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 128,
                    kCGImageSourceShouldCache: false
                ]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { throw QError("Could not read this photo.") }
                try key.add(image)
            }
        }
        guard lstat(url.path, &info) == 0, entry.stamp.matches(info) else { throw QError("File changed.") }
        return key
    }
}

// MARK: - Sort preview and safe moves

struct QFRule: Identifiable, Equatable, Codable {
    var id = UUID()
    var enabled = true
    var folder: String
    var extensions: String
    var contains = ""

    static let defaults: [QFRule] = [
        QFRule(folder: "Screenshots", extensions: "png jpg jpeg heic", contains: "screenshot, screen shot"),
        QFRule(folder: "Photos", extensions: "jpg jpeg heic heif png webp avif raw cr2 cr3 arw nef dng bmp tif tiff gif jxl"),
        QFRule(folder: "Videos", extensions: "mp4 mov avi mkv webm m4v wmv flv mpg mpeg"),
        QFRule(folder: "Music", extensions: "mp3 wav flac ogg aac opus m4a wma aiff"),
        QFRule(folder: "Documents", extensions: "doc docx pdf odt txt csv xls xlsx ppt pptx rtf md ods epub pages numbers key"),
        QFRule(folder: "Archives", extensions: "zip 7z rar tar gz bz2 xz iso"),
        QFRule(folder: "Installers", extensions: "dmg pkg mpkg"),
        QFRule(folder: "Design", extensions: "psd svg ai blend kra xcf fig sketch")
    ]

    struct Matcher {
        let folder: String
        let extensions: Set<String>
        let keywords: [String]

        init(_ rule: QFRule) throws {
            folder = rule.folder.trimmingCharacters(in: .whitespacesAndNewlines)
            guard QFSorter.validFolder(folder) else {
                throw QError("Enter a visible folder name without a path or colon. App and package folders cannot be used.")
            }
            extensions = Set(rule.extensions.lowercased().split {
                $0.isWhitespace || $0 == "," || $0 == ";"
            }.map { String($0).replacingOccurrences(of: "*.", with: "").trimmingCharacters(in: CharacterSet(charactersIn: ".")) })
            keywords = rule.contains.lowercased().split { $0 == "," || $0 == ";" }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !extensions.isEmpty || !keywords.isEmpty else {
                throw QError("Enter extensions or a filename filter for “\(folder)”.")
            }
        }

        func matches(_ name: String, _ ext: String) -> Bool {
            (extensions.isEmpty || extensions.contains("*") || extensions.contains(ext))
                && (keywords.isEmpty || keywords.contains(where: name.contains))
        }
    }
}

struct QFMove: Codable, Identifiable {
    var id: String { name }
    let name: String
    let folder: String
    var stamp: QFStamp
}

struct QFBatch: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    let root: URL
    let identity: QFIdentity
    var moves: [QFMove]
}

struct QFPreview {
    let batch: QFBatch
    let blocked: [String: String]
    let skipped: Int
    let available: [QFMove]
    let availableNames: Set<String>
    let conflicts: [QFMove]

    // Prepare these once on the scan task. Re-rendering a sheet or selecting
    // every file must not rebuild large arrays and sets on the main actor.
    init(batch: QFBatch, blocked: [String: String], skipped: Int) {
        self.batch = batch
        self.blocked = blocked
        self.skipped = skipped
        available = blocked.isEmpty ? batch.moves : batch.moves.filter { blocked[$0.name] == nil }
        availableNames = Set(available.map(\.name))
        conflicts = blocked.isEmpty ? [] : batch.moves.filter { blocked[$0.name] != nil }
    }

    func selection(_ names: Set<String>) -> QFBatch {
        var selected = batch
        selected.moves = names == availableNames ? available : available.filter { names.contains($0.name) }
        return selected
    }
}

struct QFMoveReport {
    let root: URL
    let undo: Bool
    var completed = 0
    var alreadyInPlace = 0
    var failed = 0
    var cancelled = false
    var details = [String]()
    var warning: String?
}

enum QFSorter {
    static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func isPackage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext, conformingTo: .directory) else { return false }
        return type.conforms(to: .bundle) || type.conforms(to: .package)
    }

    static func validFolder(_ name: String) -> Bool {
        valid(name) && !name.contains(":") && !name.contains("\\") && !name.hasSuffix(".")
            && name.utf8.count <= 240 && !isPackage(name)
    }

    static func openRoot(_ root: URL) throws -> (fd: Int32, identity: QFIdentity) {
        let path = root.path
        let protected = ["/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/dev", "/private/etc"]
        guard path != "/", !protected.contains(where: { path == $0 || path.hasPrefix($0 + "/") }),
              !root.pathComponents.contains(where: isPackage) else {
            throw QError("Choose a personal folder outside system and app folders.")
        }
        let values = try root.resourceValues(forKeys: [.isPackageKey, .isVolumeKey])
        guard values.isPackage != true, values.isVolume != true else {
            throw QError("Choose an ordinary folder inside this volume.")
        }
        return try qfOpenRoot(root)
    }

    // Work relative to open directory handles. A symlink cannot redirect a move.
    private static func child(_ name: String, in parent: Int32, volume: dev_t,
                              create: Bool) throws -> Int32? {
        guard validFolder(name) else { throw QError("Invalid destination folder.") }
        if create, mkdirat(parent, name, 0o755) != 0, errno != EEXIST {
            throw qfSystemError(name)
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if !create && errno == ENOENT { return nil }
            throw qfSystemError(name)
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == volume, info.st_flags & UInt32(SF_DATALESS) == 0 else {
            close(fd)
            throw QError("This destination is unavailable or on a different volume.")
        }
        return fd
    }

    private static func conflict(_ item: QFMove, _ fd: Int32) -> String? {
        do {
            guard let destination = try child(item.folder, in: fd, volume: item.stamp.identity.volume,
                                              create: false) else { return nil }
            defer { close(destination) }
            var info = stat()
            if fstatat(destination, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return "Already exists" }
            if errno != ENOENT { return "Destination unavailable" }
            return nil
        } catch { return "Folder unavailable" }
    }

    static func preview(_ selected: URL, rules: [QFRule], progress: QFProgress = { _ in }) throws -> QFPreview {
        let root = try qfCanonicalRoot(selected)
        let matchers = try rules.filter(\.enabled).map(QFRule.Matcher.init)
        guard !matchers.isEmpty else { throw QError("Enable at least one sorting rule.") }
        let handle = try openRoot(root)
        defer { close(handle.fd) }
        var batch = QFBatch(root: root, identity: handle.identity, moves: [])
        var blocked = [String: String]()
        var skipped = 0
        let ignored: Set<String> = ["part", "crdownload", "tmp", "download", "partial", "icloud"]
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [],
                                                                  options: .skipsHiddenFiles)
        for (index, url) in entries.enumerated() {
            try Task.checkCancellation()
            if index % 256 == 0 { progress("Checking · \(index.formatted()) of \(entries.count.formatted()) items") }
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let key = name.lowercased()
            var info = stat()
            guard valid(name), !ignored.contains(ext),
                  fstatat(handle.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == handle.identity.volume, info.st_mode & S_IFMT == S_IFREG,
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0, info.st_nlink == 1,
                  let rule = matchers.first(where: { $0.matches(key, ext) }) else {
                skipped += 1
                continue
            }
            let move = QFMove(name: name, folder: rule.folder, stamp: QFStamp(info))
            if let reason = conflict(move, handle.fd) { blocked[name] = reason }
            batch.moves.append(move)
        }
        try Task.checkCancellation()
        batch.moves.sort { ($0.folder, $0.name) < ($1.folder, $1.name) }
        let result = QFPreview(batch: batch, blocked: blocked, skipped: skipped)
        try Task.checkCancellation()
        return result
    }

    private static func matchingStamp(_ item: QFMove, in fd: Int32, checkRevision: Bool = true) -> QFStamp? {
        var info = stat()
        guard fstatat(fd, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
              item.stamp.matches(info, checkRevision: checkRevision) else { return nil }
        return QFStamp(info)
    }

    static func move(_ item: QFMove, root: Int32, undo: Bool) throws -> QFMove? {
        guard valid(item.name), valid(item.folder) else { throw QError("Invalid path.") }
        // An interrupted move may already be in its original location.
        if undo, matchingStamp(item, in: root, checkRevision: false) != nil { return nil }
        guard undo || matchingStamp(item, in: root) != nil else {
            throw QError("The original changed or is no longer available.")
        }
        guard let destination = try child(item.folder, in: root, volume: item.stamp.identity.volume,
                                          create: !undo) else { throw QError("The folder is missing.") }
        defer { close(destination) }
        let from = undo ? destination : root
        let to = undo ? root : destination
        guard matchingStamp(item, in: from) != nil else { throw QError("The file is missing or has changed.") }
        // A separate exists check is insufficient if another app creates the file concurrently.
        guard renameatx_np(from, item.name, to, item.name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw QError("A file with this name already exists.") }
            throw qfSystemError(item.folder)
        }
        // A successful rename updates ctime. Only record the new time for the
        // same file with its original size and modification time intact.
        var moved = item
        if !undo, let stamp = matchingStamp(item, in: to, checkRevision: false) { moved.stamp = stamp }
        return moved
    }
}

// One writer across windows. Persist the plan before moving anything so even a
// partially completed operation can be reversed after an app restart.
actor QFHistory {
    static let shared = QFHistory(file: URL.applicationSupportDirectory
        .appending(path: "QUANT/Sorter/undo.json"))
    private let file: URL

    init(file: URL) { self.file = file }

    func load() throws -> [QFBatch] {
        do { return try JSONDecoder().decode([QFBatch].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        catch { throw QError("Cannot read the undo history. \(error.localizedDescription)") }
    }

    private func store(_ batches: [QFBatch]) throws {
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(batches).write(to: file, options: .atomic)
    }

    func apply(_ selection: QFBatch, undo: Bool, progress: QFProgress = { _ in }) throws -> QFMoveReport {
        try Task.checkCancellation()
        var history = try load()
        var batch: QFBatch
        if undo {
            guard let saved = history.first(where: { $0.id == selection.id }) else {
                throw QError("This move is no longer in the undo history.")
            }
            batch = saved
        } else {
            guard !history.contains(where: { $0.id == selection.id }) else {
                throw QError("This preview was already used. Create a new one.")
            }
            batch = selection
            batch.date = Date()
        }
        guard !batch.moves.isEmpty else { throw QError("Select files to move.") }
        let handle = try QFSorter.openRoot(batch.root)
        defer { close(handle.fd) }
        guard handle.identity == batch.identity else {
            throw QError("The original folder has changed. No files were moved.")
        }
        if !undo {
            // A crash can leave this write-ahead plan on disk before the new
            // change times are known. Recovery still checks identity, size and mtime.
            var plan = batch
            for i in plan.moves.indices { plan.moves[i].stamp.revision = nil }
            history.insert(plan, at: 0)
            try store(history)
        }

        var report = QFMoveReport(root: batch.root, undo: undo)
        var pending = batch
        pending.moves = []
        for (index, move) in batch.moves.enumerated() {
            if Task.isCancelled {
                report.cancelled = true
                if undo { pending.moves += batch.moves[index...] }
                break
            }
            if index % 16 == 0 {
                progress("\(undo ? "Restoring" : "Moving") · \(index + 1) of \(batch.moves.count) files")
            }
            do {
                if let moved = try QFSorter.move(move, root: handle.fd, undo: undo) {
                    report.completed += 1
                    if !undo { pending.moves.append(moved) }
                } else {
                    report.alreadyInPlace += 1
                }
            } catch {
                report.failed += 1
                if report.details.count < 10 {
                    report.details.append("\(move.name) — \(error.localizedDescription)")
                }
                if undo { pending.moves.append(move) }
            }
        }
        history.removeAll { $0.id == batch.id }
        if !pending.moves.isEmpty { history.insert(pending, at: 0) }
        do { try store(history) }
        catch { report.warning = "The undo log still includes the full plan. \(error.localizedDescription)" }
        return report
    }
}

// MARK: - Panel lifecycle

private struct QFConfirmation: Identifiable {
    let batch: QFBatch
    let undo: Bool
    var id: UUID { batch.id }
}

private enum QFOutput {
    case map(QFTree)
    case copies(QFDuplicates)
    case preview(QFPreview)
    case report(QFMoveReport)
}

private enum QFRequest {
    case map(URL, Bool)
    case copies(URL, Bool, Bool)
    case preview(URL, [QFRule])
    case apply(QFConfirmation)

    func run(_ progress: QFProgress) async throws -> QFOutput {
        try Task.checkCancellation()
        switch self {
        case let .map(root, hidden):
            return .map(try QFTree.scan(root, hidden: hidden, progress: progress))
        case let .copies(root, hidden, similar):
            return .copies(try await QFDuplicates.scan(root, hidden: hidden, similar: similar, progress: progress))
        case let .preview(root, rules):
            return .preview(try QFSorter.preview(root, rules: rules, progress: progress))
        case .apply(let action):
            return .report(try await QFHistory.shared.apply(action.batch, undo: action.undo, progress: progress))
        }
    }
}

@MainActor private final class QFWorker: ObservableObject {
    @Published var output: QFOutput?
    @Published var error: String?
    @Published var status: String?
    @Published var history = [QFBatch]()
    private var running: Task<Void, Never>?
    private var token: UUID?

    func refreshHistory() async {
        do { history = try await QFHistory.shared.load() }
        catch { self.error = error.localizedDescription }
    }

    func clear() {
        output = nil
        error = nil
    }

    func start(_ request: QFRequest) {
        guard running == nil else { return }
        clear()
        let current = UUID()
        token = current
        status = "Preparing…"
        let gate = QFProgressGate()
        let progress: QFProgress = { [weak self] text in
            guard gate.accepts(text) else { return }
            Task { @MainActor in
                guard let self, self.token == current, self.running?.isCancelled == false else { return }
                self.status = text
            }
        }
        running = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let output = try await request.run(progress)
                await self?.finish(output, error: nil)
            } catch is CancellationError {
                await self?.finish(nil, error: nil)
            } catch {
                await self?.finish(nil, error: error.localizedDescription)
            }
        }
    }

    private func finish(_ result: QFOutput?, error message: String?) async {
        token = nil
        // A result may already be queued on the main actor when Cancel is
        // clicked. Discard stale scans, but always show any completed moves.
        if case .report = result {
            output = result
            await refreshHistory()
        } else if running?.isCancelled != true {
            output = result
            error = message
        }
        status = nil
        running = nil
    }

    func stop() {
        guard let running else { return }
        running.cancel()
        status = "Stopping…"
    }
}

struct FilesPanel: View {
    let id: String
    @StateObject private var worker = QFWorker()
    @State private var folder: URL?
    @State private var hidden = false
    @State private var similar = false
    @State private var rules = QFRule.defaults
    @State private var pending: QFConfirmation?
    @AppStorage("sorterRules") private var ruleData = Data()

    private var action: String {
        switch id {
        case "disk": return "Scan folder"
        case "duplicate": return "Compare files"
        default: return "Preview moves"
        }
    }

    private var explanation: String {
        switch id {
        case "disk":
            return "Explore logical file sizes, including subfolders. The scan skips symbolic links, cloud placeholders and other volumes."
        case "duplicate":
            return "Exact copies have matching sizes and SHA-256 hashes. The scan skips empty files, packages, links and cloud placeholders."
        default:
            return "Preview where visible files will go. Sorting leaves subfolders, links and unfinished downloads alone."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Button("Choose folder…", systemImage: "folder") {
                        Q.pickFolder { url in
                            folder = url
                            worker.clear()
                        }
                    }
                    if let folder {
                        Text(folder.path).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).textSelection(.enabled).help(folder.path)
                    }
                    Spacer(minLength: 0)
                    Button(action) { scan() }
                        .buttonStyle(.borderedProminent).disabled(folder == nil)
                }
                Text(explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if id == "sorter" {
                    QFRuleEditor(rules: $rules)
                } else {
                    HStack(spacing: 22) {
                        Toggle("Include hidden items", isOn: $hidden)
                        if id == "duplicate" {
                            Toggle("Find similar photos and videos", isOn: $similar)
                        }
                    }
                    if id == "duplicate" && similar {
                        Text("Visual matches are approximate. QUANT compares photo thumbnails or three frames from a MOV, MP4 or M4V video.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .disabled(worker.status != nil)

            if let status = worker.status {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).monospacedDigit()
                    Spacer()
                    Button("Cancel") { worker.stop() }
                }
            }
            if let error = worker.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).textSelection(.enabled)
            }
            switch worker.output {
            case .map(let tree): QFMapView(tree: tree).id(tree.id)
            case .copies(let result): QFCopyResults(result: result).id(result.id)
            case .preview(let preview):
                QFSelectionView(preview: preview) { pending = QFConfirmation(batch: $0, undo: false) }
                    .id(preview.batch.id)
            case .report(let report): QFReportView(report: report)
            case nil: EmptyView()
            }
            if id == "sorter", !worker.history.isEmpty, worker.status == nil {
                QFHistoryView(batches: worker.history) { pending = QFConfirmation(batch: $0, undo: true) }
            }
        }
        .onChange(of: hidden) { worker.clear() }
        .onChange(of: similar) { worker.clear() }
        .onChange(of: rules) {
            worker.clear()
            if let data = try? JSONEncoder().encode(rules) { ruleData = data }
        }
        .task {
            if id == "sorter" {
                if let saved = try? JSONDecoder().decode([QFRule].self, from: ruleData) { rules = saved }
                await worker.refreshHistory()
            }
        }
        .onDisappear { worker.stop() }
        .alert(item: $pending) { operation in
            let count = operation.batch.moves.count
            let verb = operation.undo ? "Restore" : "Move"
            let detail = operation.undo
                ? "Restore files to their original folder. Empty folders will remain."
                : "Create missing subfolders and save an undo record on this Mac."
            return Alert(
                title: Text("\(verb) \(qfCount(count))?"),
                message: Text("\(operation.batch.root.path)\n\n\(detail) Changed files and occupied destinations will be skipped."),
                primaryButton: .default(Text(verb)) { worker.start(.apply(operation)) },
                secondaryButton: .cancel()
            )
        }
    }

    private func scan() {
        guard let folder else { return }
        switch id {
        case "disk": worker.start(.map(folder, hidden))
        case "duplicate": worker.start(.copies(folder, hidden, similar))
        default: worker.start(.preview(folder, rules))
        }
    }
}

// MARK: - Shared result controls

struct QFPageWindow {
    let page: Int
    let pages: Int
    let range: Range<Int>

    init(count: Int, size: Int, page requested: Int) {
        let step = max(1, size)
        pages = max(0, count - 1) / step + 1
        page = min(pages, max(1, requested))
        let first = (page - 1) * step
        range = first..<(first + min(step, max(0, count - first)))
    }
}

private struct QFPage<Content: View>: View {
    let count: Int
    var size = 12
    @ViewBuilder let content: (Int) -> Content
    @State private var page = 1

    var body: some View {
        let window = QFPageWindow(count: count, size: size, page: page)
        VStack(alignment: .leading, spacing: 8) {
            if count > size {
                HStack(spacing: 10) {
                    Text("\(window.range.lowerBound + 1)–\(window.range.upperBound) of \(count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("First page", systemImage: "chevron.left.2") { page = 1 }
                        .disabled(window.page == 1).help("First page")
                    Button("Previous page", systemImage: "chevron.left") { page = window.page - 1 }
                        .disabled(window.page == 1).help("Previous page")
                    TextField("Page", value: Binding(get: { window.page }, set: {
                        page = min(max(1, $0), window.pages)
                    }), format: .number.grouping(.never))
                    .frame(width: 50).multilineTextAlignment(.center).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Go to page").help("Enter a page number")
                    Text("of \(window.pages)").monospacedDigit().foregroundStyle(.secondary)
                    Button("Next page", systemImage: "chevron.right") { page = window.page + 1 }
                        .disabled(window.page == window.pages).help("Next page")
                    Button("Last page", systemImage: "chevron.right.2") { page = window.pages }
                        .disabled(window.page == window.pages).help("Last page")
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
            }
            ForEach(window.range, id: \.self) { index in content(index) }
        }
    }
}

private struct QFPathRow: View {
    let url: URL
    let bytes: Int64
    var showParent = true
    var enter: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if let enter { enter() } else { Q.reveal(url) }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: enter == nil ? "doc" : "folder.fill")
                        .foregroundStyle(enter == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                        .frame(width: 19)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if showParent {
                            Text(url.deletingLastPathComponent().path).lineLimit(1)
                                .truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(url.path)
            Text(qfSize(bytes)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
            Button("Copy path", systemImage: "doc.on.doc") { Q.copy(url.path) }
                .labelStyle(.iconOnly).help("Copy path")
            Button("Show in Finder", systemImage: "folder") { Q.reveal(url) }
                .labelStyle(.iconOnly).help("Show in Finder")
        }
        .controlSize(.small)
    }
}

// MARK: - Interactive disk map

private struct QFMapView: View {
    let tree: QFTree
    @State private var folder = 0
    @State private var largest = false

    var body: some View {
        let node = tree.nodes[folder]
        let indices = largest ? tree.largest : node.children
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(qfSize(tree.stats.bytes)) · \(qfCount(tree.stats.files))").font(.headline)
                    Text("Logical size · \(tree.stats.skipped.formatted()) skipped")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("View", selection: $largest) {
                    Text("Map").tag(false)
                    Text("Largest files").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 205)
            }
            if largest {
                Text("Up to 200 largest files in the scan").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    Button("Up one level", systemImage: "arrow.up") { folder = node.parent }
                        .labelStyle(.iconOnly).help("Up one level").disabled(folder == 0)
                    Button("Scan root", systemImage: "house") { folder = 0 }
                        .labelStyle(.iconOnly).help("Return to the scanned folder").disabled(folder == 0)
                    Text(tree.url(folder).path).lineLimit(1).truncationMode(.middle)
                        .help(tree.url(folder).path).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Text(qfSize(node.bytes)).monospacedDigit()
                }
                if node.bytes > 0 {
                    GeometryReader { proxy in
                        ZStack(alignment: .topLeading) {
                            ForEach(tree.tiles(in: CGRect(origin: .zero, size: proxy.size), at: folder)) { tile in
                                QFMapTile(tile: tile, tree: tree) { index in
                                    if tree.nodes[index].folder { folder = index }
                                    else { Q.reveal(tree.url(index)) }
                                }
                            }
                        }
                    }
                    .frame(height: 210)
                    Text("Select a folder to explore it. Select a file to show it in Finder.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if indices.isEmpty {
                Text(largest ? "No files found." : "This folder has no visible entries.").foregroundStyle(.secondary)
            }
            QFPage(count: indices.count) { i in
                let index = indices[i]
                let item = tree.nodes[index]
                QFPathRow(url: tree.url(index), bytes: item.bytes, showParent: largest,
                          enter: item.folder ? { folder = index } : nil)
            }
            .id(largest ? -1 : folder)
        }
    }
}

private struct QFMapTile: View {
    let tile: QFTree.Tile
    let tree: QFTree
    let open: (Int) -> Void
    private static let palette: [Color] = [.mint, .blue, .orange, .purple, .teal, .pink, .indigo]

    var body: some View {
        let rect = tile.rect
        let color = tile.index == nil ? Color.secondary : Self.palette[tile.id % Self.palette.count]
        let label = tile.index.map { tree.nodes[$0].name } ?? "Other items"
        let isFolder = tile.index.map { tree.nodes[$0].folder } ?? false
        if rect.width > 3 && rect.height > 3 {
            Button {
                if let index = tile.index { open(index) }
            } label: {
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.27))
                    if rect.width >= 53 && rect.height >= 31 {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                if isFolder && rect.width > 110 { Image(systemName: "folder.fill") }
                                Text(label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            }
                            .font(rect.width > 110 ? .body : .caption)
                            if rect.height > 49 && rect.width > 65 {
                                Text(qfSize(tile.size)).font(.caption).lineLimit(1)
                            }
                        }
                        .padding(7)
                    }
                }
                .frame(width: rect.width - 3, height: rect.height - 3)
                .clipped()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(tile.index == nil)
            .accessibilityLabel("\(label), \(qfSize(tile.size))")
            .help("\(label) · \(qfSize(tile.size))")
            .position(x: rect.midX, y: rect.midY)
        }
    }
}

// MARK: - Comparison groups

private struct QFCopyResults: View {
    let result: QFDuplicates
    @State private var query = ""
    @State private var filtered: [QFDuplicates.Group] = []
    @State private var completedQuery = ""

    var body: some View {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = key.isEmpty ? result.groups : filtered
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("\(qfCount(result.groups.count, "group")) · \(qfCount(result.stats.files)) scanned · \(result.stats.skipped.formatted()) skipped")
                .font(.headline)
            if result.extraBytes > 0 {
                Text("\(qfSize(result.extraBytes)) in extra exact copies, measured by logical size.")
                    .foregroundStyle(.secondary)
            }
            if result.unreadableMedia > 0 {
                Text("\(result.unreadableMedia) media previews could not be read.")
                    .foregroundStyle(.secondary)
            }
            if result.groups.isEmpty {
                Text("No matching files found.").foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("Find a file by name", text: $query).textFieldStyle(.roundedBorder)
                    if !query.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly).buttonStyle(.plain).help("Clear search")
                    }
                }
                if !key.isEmpty && key != completedQuery {
                    ProgressView("Searching results…").controlSize(.small)
                } else if groups.isEmpty {
                    Text("No filenames match your search.").foregroundStyle(.secondary)
                } else {
                    if !key.isEmpty {
                        Text("\(qfCount(groups.count, "group")) · Matching filenames shown first")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    QFPage(count: groups.count, size: 4) { i in
                        let group = groups[i]
                        GroupBox {
                            QFPage(count: group.files.count, size: 6) { j in
                                let file = group.files[j]
                                QFPathRow(url: file.url, bytes: file.stamp.size)
                            }
                            .padding(5)
                        } label: {
                            Label("\(group.exact ? "Exact copies" : "Similar media") · \(qfCount(group.files.count))",
                                  systemImage: group.exact ? "doc.on.doc" : "photo.on.rectangle")
                        }
                    }
                    .id(key)
                }
            }
        }
        .task(id: key) {
            guard !key.isEmpty else { filtered = []; completedQuery = ""; return }
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let matches = try await result.matchingGroups(key)
                try Task.checkCancellation()
                filtered = matches
                completedQuery = key
            } catch { /* The query changed or the view closed. */ }
        }
    }
}

// MARK: - Sort rules and move review

private struct QFRuleEditor: View {
    @Binding var rules: [QFRule]

    var body: some View {
        DisclosureGroup("Sorting rules · \(rules.filter(\.enabled).count) enabled") {
            VStack(alignment: .leading, spacing: 9) {
                Text("The first matching rule wins. Separate extensions with spaces and optional filename filters with commas. Use * for any extension.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text("Folder").frame(width: 124, alignment: .leading)
                    Text("Extensions").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Name contains").frame(width: 135, alignment: .leading)
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.leading, 26).padding(.trailing, 27)
                ForEach($rules) { $rule in
                    let id = rule.id
                    HStack(spacing: 8) {
                        Toggle("Enable \(rule.folder)", isOn: $rule.enabled).labelsHidden().frame(width: 18)
                        TextField("Folder", text: $rule.folder).frame(width: 124)
                        TextField("jpg png", text: $rule.extensions)
                            .accessibilityLabel("File extensions").help(rule.extensions)
                        TextField("Optional", text: $rule.contains)
                            .accessibilityLabel("Name contains").frame(width: 135)
                        Menu {
                            Button("Move up", systemImage: "arrow.up") { reorder(id, by: -1) }
                                .disabled(id == rules.first?.id)
                            Button("Move down", systemImage: "arrow.down") { reorder(id, by: 1) }
                                .disabled(id == rules.last?.id)
                            Divider()
                            Button("Remove rule", systemImage: "minus.circle") { rules.removeAll { $0.id == id } }
                        } label: { Label("Rule options", systemImage: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).labelStyle(.iconOnly)
                        .frame(width: 19).help("Rule options")
                    }
                }
                HStack {
                    Button("Add rule", systemImage: "plus") {
                        rules.append(QFRule(folder: "", extensions: ""))
                    }
                    Spacer()
                    Button("Restore defaults") { rules = QFRule.defaults }
                }
            }
            .padding(.top, 8)
            .textFieldStyle(.roundedBorder)
        }
    }

    private func reorder(_ id: UUID, by offset: Int) {
        guard let index = rules.firstIndex(where: { $0.id == id }), rules.indices.contains(index + offset)
        else { return }
        rules.swapAt(index, index + offset)
    }
}

private struct QFSelectionView: View {
    let preview: QFPreview
    let confirm: (QFBatch) -> Void
    @State private var selected: Set<String>
    @State private var blockedOnly = false

    init(preview: QFPreview, confirm: @escaping (QFBatch) -> Void) {
        self.preview = preview
        self.confirm = confirm
        _selected = State(initialValue: preview.availableNames)
    }

    var body: some View {
        let moves = blockedOnly ? preview.conflicts : preview.batch.moves
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack {
                Text("\(selected.count) selected · \(preview.blocked.count) blocked · \(preview.skipped) ignored")
                    .font(.headline)
                Spacer()
                Button("Move selected…") { confirm(preview.selection(selected)) }
                    .buttonStyle(.borderedProminent).disabled(selected.isEmpty || blockedOnly)
            }
            if moves.isEmpty {
                Text("No files match the enabled rules.").foregroundStyle(.secondary)
            } else {
                HStack {
                    if blockedOnly {
                        Text("Blocked files will stay in place.").foregroundStyle(.secondary)
                    } else {
                        Button("Select all") { selected = preview.availableNames }
                        Button("Deselect all") { selected.removeAll() }
                    }
                    Spacer()
                    if !preview.conflicts.isEmpty {
                        Button(blockedOnly ? "Show all files" : "Review blocked files") { blockedOnly.toggle() }
                    } else {
                        Text("Existing files will be kept.").foregroundStyle(.secondary)
                    }
                }
                .controlSize(.small)
                QFPage(count: moves.count) { i in
                    let move = moves[i]
                    let reason = preview.blocked[move.name]
                    HStack(spacing: 8) {
                        if reason != nil {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange).accessibilityHidden(true)
                            Text(move.name).lineLimit(1).truncationMode(.middle).help(move.name)
                                .textSelection(.enabled)
                        } else {
                            Toggle(isOn: Binding(get: { selected.contains(move.name) }, set: { value in
                                if value { selected.insert(move.name) } else { selected.remove(move.name) }
                            })) {
                                Text(move.name).lineLimit(1).truncationMode(.middle)
                            }
                            .help(move.name)
                        }
                        Spacer(minLength: 0)
                        if let reason {
                            Text(reason).foregroundStyle(.orange).font(.caption)
                        }
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Label(move.folder, systemImage: "folder").lineLimit(1)
                            .frame(width: 150, alignment: .leading).help(move.folder)
                    }
                }
                .id(blockedOnly)
            }
        }
    }
}

private struct QFReportView: View {
    let report: QFMoveReport

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text("\(report.undo ? "Restored" : "Moved") \(report.completed) · \(report.failed) skipped")
                    .font(.headline)
                Spacer()
                Button("Show in Finder", systemImage: "folder") { Q.reveal(report.root) }
            }
            if report.cancelled { Text("Stopped before completing the batch.").foregroundStyle(.secondary) }
            if report.alreadyInPlace > 0 {
                Text("Already in the original folder · \(qfCount(report.alreadyInPlace))")
                    .foregroundStyle(.secondary)
            }
            if let warning = report.warning { Text(warning).foregroundStyle(.orange) }
            if !report.details.isEmpty {
                DisclosureGroup("Skipped files · first \(report.details.count)") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(report.details.indices, id: \.self) { i in
                            Text(report.details[i]).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
                }
            }
        }
    }
}

private struct QFHistoryView: View {
    let batches: [QFBatch]
    let confirm: (QFBatch) -> Void
    @State private var chosen: UUID?

    var body: some View {
        if let batch = batches.first(where: { $0.id == chosen }) ?? batches.first {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Picker("Previous moves", selection: Binding(get: { batch.id }, set: { chosen = $0 })) {
                            ForEach(batches) { entry in
                                Text("\(entry.date.formatted(date: .abbreviated, time: .shortened)) · \(qfCount(entry.moves.count))")
                                    .tag(entry.id)
                            }
                        }
                        .frame(maxWidth: 380)
                        Spacer()
                        Button("Undo…", systemImage: "arrow.uturn.backward") { confirm(batch) }
                    }
                    Text(batch.root.path).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary).help(batch.root.path)
                    DisclosureGroup("Review files") {
                        QFPage(count: batch.moves.count) { i in
                            let move = batch.moves[i]
                            Text("\(move.folder)/\(move.name)").lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .help("\(move.folder)/\(move.name)")
                        }
                        .id(batch.id).padding(.top, 6)
                    }
                }
                .padding(5)
            }
        }
    }
}
