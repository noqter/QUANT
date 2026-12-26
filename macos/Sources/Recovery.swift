import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct RecoveryPanel: View {
    let id: String

    var body: some View {
        switch id {
        case "uninstall": RecoveryInspector()
        case "restore": RecoveryCopies()
        default: EmptyView()
        }
    }
}

private struct RecoveryInspector: View {
    @State private var report: RecoveryDisk.Report?
    @State private var job: Task<Void, Never>?
    @State private var confirm = false
    @State private var moved = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button("Choose App…", systemImage: "app") {
                    let panel = NSOpenPanel()
                    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
                    panel.allowedContentTypes = [.applicationBundle]
                    panel.resolvesAliases = false
                    panel.prompt = "Inspect"
                    Q.presentChooser(panel) { files in
                        if let url = files.first { inspect(url) }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(job != nil)
                if job != nil {
                    ProgressView().controlSize(.small)
                    Text(report == nil ? "Checking files…" : "Moving app…").foregroundStyle(.secondary)
                    if report == nil { Button("Cancel") { job?.cancel() } }
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            }
            if let report {
                if moved {
                    Label("Moved \(report.app.url.lastPathComponent) to the Trash. Related files were left in place.",
                          systemImage: "checkmark.circle")
                } else {
                    appDetails(report)
                }
                relatedFiles(report)
            } else if job == nil {
                Text("Choose a macOS app to see its size, bundle identifier and possible matches in your Library.")
                Text("Only the selected app can be moved to the Trash, after confirmation. Use the developer’s uninstaller for apps with drivers or system extensions.")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { job?.cancel() }
        .alert("Move \(report?.app.url.lastPathComponent ?? "this app") to the Trash?",
               isPresented: $confirm, presenting: report?.app) { app in
            Button("Move to Trash", role: .destructive) { trash(app) }
            Button("Cancel", role: .cancel) {}
        } message: { app in
            Text("QUANT will move only this application and its contents. Files in your Library will stay in place.\n\n\(app.url.path)")
        }
    }

    private func appDetails(_ report: RecoveryDisk.Report) -> some View {
        let app = report.app
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(app.url.path).foregroundStyle(.secondary).textSelection(.enabled)
                LabeledContent("Bundle ID", value: app.bundleID.isEmpty ? "Unknown" : String(app.bundleID.prefix(220)))
                    .textSelection(.enabled)
                LabeledContent("Version", value: String(app.version.prefix(80)))
                LabeledContent("App size", value: report.size)
                Divider()
                if let reason = report.restriction {
                    Label(reason, systemImage: "lock").foregroundStyle(.secondary)
                }
                HStack {
                    Button("Show in Finder") { Q.reveal(app.url) }
                    Button("Refresh") { inspect(app.url) }
                    Spacer()
                    Button("Move App to Trash…", role: .destructive) { confirm = true }
                        .disabled(report.restriction != nil)
                }
                .disabled(job != nil)
            }
            .padding(6)
        } label: {
            Text(app.url.lastPathComponent).font(.headline)
        }
    }

    private func relatedFiles(_ report: RecoveryDisk.Report) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("These estimates cover readable files in common Library locations that match the bundle ID. Other apps may share these files.")
                    .font(.callout).foregroundStyle(.secondary)
                if report.matches.isEmpty {
                    Text("No accessible matches found.")
                }
                ForEach(report.matches) { match in
                    Divider()
                    HStack {
                        Text((match.url.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(2).truncationMode(.middle).help(match.url.path).textSelection(.enabled)
                        Spacer()
                        Text(match.size).monospacedDigit().foregroundStyle(.secondary)
                        Button("Reveal") { Q.reveal(match.url) }
                            .accessibilityLabel("Reveal \(match.url.path) in Finder")
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Possible related files").font(.headline)
        }
    }

    private func inspect(_ url: URL) {
        moved = false
        problem = nil
        report = nil
        job = Task {
            defer { job = nil }
            do { report = try await RecoveryDisk().inspect(url) }
            catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }

    private func trash(_ app: RecoveryDisk.AppInfo) {
        problem = nil
        job = Task {
            defer { job = nil }
            do {
                try await RecoveryDisk().trash(app)
                moved = true
            } catch is CancellationError {}
            catch { problem = error.localizedDescription }
        }
    }
}

// Keep the number of views bounded even when thousands of items were dropped.
struct RecoveryPage {
    static let size = 5
    let total: Int
    let range: Range<Int>
    let indices: [Int]
    var lastPage: Int { max(0, total - 1) / Self.size }

    init(count: Int, page: Int, failures: [Int]? = nil) {
        let total = failures?.count ?? count
        let start = min(max(0, page), max(0, total - 1) / Self.size) * Self.size
        let range = start..<min(total, start + Self.size)
        self.total = total
        self.range = range
        indices = failures.map { Array($0[range]) } ?? Array(range)
    }
}

// Keep successful copies when resuming an interrupted job or retrying failed items.
struct RecoveryBatch {
    private(set) var results: [Result<URL, Error>] = []
    private(set) var queue: [Int] = []
    private(set) var processed = 0

    var failures: [Int] {
        results.indices.filter { index in
            if case .failure = results[index] { return true }
            return false
        }
    }

    var current: Int? { queue.indices.contains(processed) ? queue[processed] : nil }

    mutating func prepare(count: Int) {
        queue = failures + Array(results.count..<count)
        processed = 0
    }

    mutating func record(_ result: Result<URL, Error>) {
        guard let index = current else { return }
        if index == results.count { results.append(result) }
        else { results[index] = result }
        processed += 1
    }
}

enum RecoveryDropTarget {
    case sources, destination

    func accepts(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(RecoveryDisk.local) else { return false }
        return self == .sources || urls.count == 1
    }
}

private struct RecoveryCopies: View {
    @State private var sources: [URL] = []
    @State private var destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    @State private var batch = RecoveryBatch()
    @State private var job: Task<Void, Never>?
    @State private var page = 0
    @State private var failuresOnly = false
    @State private var dropping: RecoveryDropTarget?
    @State private var verifyingFolder = false
    @State private var cancelled = false
    @State private var checking = false
    @State private var trashUnavailable = false
    @State private var destinationProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Open Trash in Finder", systemImage: "trash", action: openTrash)
                    if trashUnavailable {
                        Label("Couldn’t open the Trash. Click the Trash icon in the Dock.", systemImage: "exclamationmark.triangle")
                    }
                    Text("Select the item and choose **File → Put Back** to restore it to its original folder.")
                    Text("If Put Back is unavailable, drag the item to a folder in Finder.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            } label: {
                Text("Restore from the Trash").font(.headline)
            }
            selection
            if sources.isEmpty {
                Text("QUANT can’t recover permanently deleted files without a backup.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDisappear { job?.cancel() }
    }

    // Only ask Finder to open the Trash on explicit request. Never enumerate it.
    private func openTrash() {
        guard let folder = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first else {
            trashUnavailable = true
            return
        }
        trashUnavailable = !NSWorkspace.shared.open(folder)
    }

    private var selection: some View {
        let failures = job == nil ? batch.failures : []
        let complete = job == nil && !sources.isEmpty && batch.results.count == sources.count && failures.isEmpty
        let visible = RecoveryPage(count: sources.count, page: page, failures: failuresOnly ? failures : nil)
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                dropArea(.sources) {
                    if sources.isEmpty {
                        Button("Choose Files or Folders…", systemImage: "folder", action: choose)
                            .buttonStyle(.borderedProminent)
                        Text("Or drop backup files and folders here.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text(sources.count == 1 ? "Source" : "\(sources.count) items")
                            Spacer()
                            Button("Change…", action: choose).accessibilityLabel("Change source items")
                            Button("Clear") { select([]) }
                        }
                        if sources.count == 1 { path(sources[0]) }
                    }
                }
                Divider()
                dropArea(.destination) {
                    HStack {
                        Text(complete ? "Copied to" : "Copy to").fixedSize()
                        if let destination { path(destination) }
                        Spacer()
                        Button(destination == nil ? "Choose Folder…" : "Change…") {
                            Q.pickFolder { folder in chooseDestination(folder) }
                        }
                        .accessibilityLabel("Choose destination folder")
                    }
                    if job == nil {
                        Text("Drop a folder here to change the destination.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let destinationProblem {
                    Label(destinationProblem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if verifyingFolder {
                    HStack {
                        ProgressView("Checking destination…").controlSize(.small)
                        Spacer()
                        Button("Cancel", role: .cancel) { job?.cancel() }
                    }
                } else if !sources.isEmpty {
                    controls(failures: failures.count)
                    if sources.count > 1 || !batch.results.isEmpty {
                        ForEach(visible.indices, id: \.self) { i in
                            if sources.indices.contains(i) {
                                Divider()
                                sourceRow(sources[i], index: i)
                            }
                        }
                    }
                    if sources.count > RecoveryPage.size {
                        if !failures.isEmpty && failures.count < sources.count {
                            Button(failuresOnly ? "Show all items" : "Show failures (\(failures.count))") {
                                failuresOnly.toggle()
                                page = 0
                            }
                        }
                        if visible.lastPage > 0 { pagination(visible) }
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Copy from a backup").font(.headline)
        }
    }

    // Keep Finder drops for the backup and its destination disjoint. A drop
    // only changes the selection. Copying always needs a separate action.
    private func dropArea<Content: View>(_ target: RecoveryDropTarget,
                                         @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6, content: content)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(6)
        .contentShape(Rectangle())
        .disabled(job != nil)
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(dropping == target ? Color.accentColor : .clear, lineWidth: 2)
                .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard job == nil else { return false }
            guard target.accepts(urls) else {
                if target == .destination { destinationProblem = "Drop one local folder. The destination hasn’t changed." }
                return false
            }
            switch target {
            case .sources: select(urls)
            case .destination: chooseDestination(urls[0])
            }
            return true
        } isTargeted: { active in
            if active && job == nil { dropping = target }
            else if dropping == target { dropping = nil }
        }
    }

    private func chooseDestination(_ folder: URL) {
        guard job == nil else { return }
        destinationProblem = nil
        verifyingFolder = true
        job = Task {
            defer { verifyingFolder = false; job = nil }
            do {
                try await RecoveryDisk().checkDestination(folder, for: sources)
                try Task.checkCancellation()
                guard destination != folder else { return }
                destination = folder
                resetResults()
            } catch is CancellationError {
            } catch {
                destinationProblem = "Destination unchanged. " + error.localizedDescription
            }
        }
    }

    private func path(_ url: URL) -> some View {
        Text((url.path as NSString).abbreviatingWithTildeInPath)
            .lineLimit(1).truncationMode(.middle).help(url.path)
            .textSelection(.enabled).foregroundStyle(.secondary)
    }

    @ViewBuilder private func controls(failures: Int) -> some View {
        if let job, let current = batch.current, sources.indices.contains(current) {
            HStack {
                ProgressView().controlSize(.small)
                if checking {
                    Text("Checking destination…")
                } else {
                    Text("Copying \(batch.processed + 1) of \(batch.queue.count)").monospacedDigit()
                    Text(sources[current].lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { job.cancel() }
            }
        } else if job == nil {
            let copied = batch.results.count - failures
            if copied == sources.count {
                if copied > 1 {
                    Label("\(copied) items copied", systemImage: "checkmark.circle.fill")
                }
            } else {
                if cancelled || !batch.results.isEmpty {
                    Text((cancelled ? "Cancelled. " : "") + "\(copied) of \(sources.count) copied" +
                         (failures > 0 ? " · \(failures) failed" : ""))
                } else {
                    Text("QUANT keeps the originals and adds a number if a name is taken.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(copyTitle(failures: failures), systemImage: "doc.on.doc") {
                    if let destination { restore(to: destination) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(destination == nil)
            }
        }
    }

    private func copyTitle(failures: Int) -> String {
        if cancelled || (!batch.results.isEmpty && batch.results.count < sources.count) { return "Resume Copy" }
        if failures > 0 { return failures == 1 ? "Retry Failed Item" : "Retry Failed Items" }
        return sources.count == 1 ? "Copy 1 Item" : "Copy \(sources.count) Items"
    }

    private func pagination(_ visible: RecoveryPage) -> some View {
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                Button("First page", systemImage: "chevron.left.2") { page = 0 }.help("First page")
                Button("Previous page", systemImage: "chevron.left") { page -= 1 }.help("Previous page")
            }
            .disabled(visible.range.lowerBound == 0)
            Text("\(visible.range.lowerBound + 1)–\(visible.range.upperBound) of \(visible.total)")
                .monospacedDigit().foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Button("Next page", systemImage: "chevron.right") { page += 1 }.help("Next page")
                Button("Last page", systemImage: "chevron.right.2") { page = visible.lastPage }.help("Last page")
            }
            .disabled(visible.range.upperBound == visible.total)
        }
        .labelStyle(.iconOnly)
    }

    private func sourceRow(_ url: URL, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if sources.count > 1 { path(url) }
            if index < batch.results.count {
                switch batch.results[index] {
                case .success(let output):
                    HStack {
                        Label(output.lastPathComponent, systemImage: "checkmark.circle")
                            .lineLimit(1).truncationMode(.middle).help(output.path)
                        Spacer()
                        Button("Show in Finder") { Q.reveal(output) }
                            .accessibilityLabel("Show \(output.lastPathComponent) in Finder")
                    }
                case .failure(let error):
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.message = "Choose files or folders from a backup you can open in Finder."
        panel.prompt = "Choose"
        Q.presentChooser(panel) { select($0) }
    }

    private func select(_ urls: [URL]) {
        sources = urls
        resetResults()
    }

    private func resetResults() {
        batch = RecoveryBatch()
        destinationProblem = nil
        cancelled = false
        page = 0
        failuresOnly = false
    }

    private func restore(to folder: URL) {
        guard job == nil else { return }
        batch.prepare(count: sources.count)
        destinationProblem = nil
        checking = true
        page = 0
        failuresOnly = false
        job = Task {
            defer {
                job = nil
                checking = false
                let failed = batch.failures.count
                failuresOnly = sources.count > RecoveryPage.size && failed > 0 && failed < sources.count
                page = 0
            }
            let disk = RecoveryDisk()
            do {
                try await disk.checkDestination(folder, for: sources)
            } catch is CancellationError {
                cancelled = true
                return
            } catch {
                destinationProblem = error.localizedDescription
                return
            }
            cancelled = false
            checking = false
            while let row = batch.current {
                do {
                    let output = try await disk.recover(sources[row], to: folder)
                    batch.record(.success(output))
                } catch is CancellationError {
                    cancelled = true
                    break
                } catch {
                    batch.record(.failure(error))
                }
            }
        }
    }
}

// Keep directory walks, metadata reads and file operations off the UI thread.
actor RecoveryDisk {
    private let fm = FileManager.default
    // For a batch of same-named backups avoid trying every occupied number
    // again. The original name is always tried first and every rename is exclusive.
    private var nextNumber: [URL: Int] = [:]

    struct Snapshot: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: UInt64?
        let modified: Date?
        let type: FileAttributeType?

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let dev = attributes[.systemNumber] as? NSNumber,
                  let ino = attributes[.systemFileNumber] as? NSNumber else {
                throw QError("Could not verify the identity of \(url.lastPathComponent).")
            }
            device = dev.uint64Value
            inode = ino.uint64Value
            size = (attributes[.size] as? NSNumber)?.uint64Value
            modified = attributes[.modificationDate] as? Date
            type = attributes[.type] as? FileAttributeType
        }

        func sameItem(as other: Snapshot) -> Bool { device == other.device && inode == other.inode }
    }

    struct AppInfo: Equatable {
        let url: URL
        let bundle: Snapshot
        let metadata: Snapshot
        let binary: Snapshot?
        let bundleID: String
        let version: String
        let executable: String
    }

    struct Match: Identifiable {
        let url: URL
        let size: String
        var id: URL { url }
    }

    struct Report {
        let app: AppInfo
        let size: String
        let matches: [Match]
        let restriction: String?
    }

    private func kind(_ url: URL) throws -> FileAttributeType? {
        try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }

    // Darwin path APIs discard a file URL's authority. Never reinterpret a remote URL as a local path.
    static func local(_ url: URL) -> Bool {
        url.isFileURL && ["", "localhost"].contains(url.host?.lowercased() ?? "") &&
            url.path.hasPrefix("/") && !url.path.contains("\0")
    }

    private func executableSnapshot(_ name: String, in contents: URL) -> Snapshot? {
        guard !["", ".", ".."].contains(name), !name.contains("/"), !name.contains("\0"),
              name.utf8.count <= 1024 else { return nil }
        let directory = contents.appendingPathComponent("MacOS", isDirectory: true)
        let file = directory.appendingPathComponent(name, isDirectory: false)
        guard (try? kind(directory)) == .typeDirectory, let binary = try? Snapshot(file),
              binary.type == .typeRegular, fm.isExecutableFile(atPath: file.path) else { return nil }
        return binary
    }

    // Read the plist as data. Never load the selected bundle or run its executable.
    private func describe(_ url: URL) throws -> AppInfo {
        guard Self.local(url), url.pathExtension.lowercased() == "app" else {
            throw QError("Choose a local macOS application.")
        }
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let plist = contents.appendingPathComponent("Info.plist", isDirectory: false)
        let bundle = try Snapshot(url)
        guard bundle.type == .typeDirectory, try kind(contents) == .typeDirectory else {
            throw QError("Choose a macOS application directly, without using a link or alias.")
        }
        let metadata = try Snapshot(plist)
        guard metadata.type == .typeRegular else { throw QError("This application has no regular Info.plist.") }
        let handle = try FileHandle(forReadingFrom: plist)
        defer { try? handle.close() }
        let limit = 2 * 1024 * 1024
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL" else {
            throw QError("This application has an invalid or unusually large Info.plist.")
        }
        let version = info["CFBundleShortVersionString"] as? String ?? info["CFBundleVersion"] as? String
        let executable = info["CFBundleExecutable"] as? String ?? ""
        return AppInfo(url: url, bundle: bundle, metadata: metadata,
                       binary: executableSnapshot(executable, in: contents),
                       bundleID: info["CFBundleIdentifier"] as? String ?? "",
                       version: version ?? "Unknown", executable: executable)
    }

    // The identifier is supplied by the selected app. Only allow literal, bounded path components.
    private func validID(_ value: String) -> Bool {
        value.utf8.count <= 220 && value.contains(".") &&
            value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty } &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    private func restriction(for app: AppInfo) -> String? {
        let path = app.url.path
        let identifier = app.bundleID.lowercased()
        guard validID(app.bundleID) else { return "The app has no usable bundle identifier." }
        if identifier.hasPrefix("com.apple.") || path.hasPrefix("/System/") {
            return "Apple and system apps are protected."
        }
        if identifier == Bundle.main.bundleIdentifier?.lowercased() || path == Bundle.main.bundleURL.path {
            return "QUANT can’t move itself to the Trash."
        }
        guard app.binary != nil else { return "The app’s executable could not be verified." }
        let locations = ["/Applications", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        guard locations.contains(app.url.deletingLastPathComponent().path),
              app.url.resolvingSymlinksInPath().path == path,
              (try? app.url.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true else {
            return "Only apps directly inside /Applications or ~/Applications can be moved to the Trash."
        }
        guard fm.isDeletableFile(atPath: path) else {
            return "You don’t have permission to move this app."
        }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty ||
            NSWorkspace.shared.runningApplications.contains(where: { $0.executableURL?.path.hasPrefix(path + "/") == true }) {
            return "Quit the app and its helpers, then refresh."
        }
        return nil
    }

    private func measuredSize(_ url: URL) throws -> String {
        var bytes: Int64 = 0
        var partial = false
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        if try kind(url) == .typeRegular {
            guard let count = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return "Unknown" }
            bytes = Int64(count)
        } else {
            guard let entries = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
                partial = true
                return true
            }) else { return "Unknown" }
            for case let file as URL in entries {
                try Task.checkCancellation()
                guard let values = try? file.resourceValues(forKeys: keys) else {
                    partial = true
                    continue
                }
                if values.isRegularFile == true {
                    guard let size = values.fileSize, size <= Int64.max - bytes else {
                        partial = true
                        continue
                    }
                    bytes += Int64(size)
                }
            }
        }
        let result = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return partial ? "\(result) (partial)" : result
    }

    func inspect(_ url: URL, library: URL? = nil) throws -> Report {
        try Task.checkCancellation()
        let app = try describe(url)
        let size = try measuredSize(url)
        var matches: [Match] = []
        if validID(app.bundleID), let base = library ?? fm.urls(for: .libraryDirectory, in: .userDomainMask).first,
           (try? kind(base)) == .typeDirectory {
            for (category, suffix) in [("Application Support", ""), ("Caches", ""), ("Preferences", ".plist"),
                                       ("Saved Application State", ".savedState"), ("Logs", ""), ("WebKit", ""),
                                       ("HTTPStorages", "")] {
                try Task.checkCancellation()
                let directory = base.appendingPathComponent(category)
                let item = directory.appendingPathComponent(app.bundleID + suffix)
                guard (try? kind(directory)) == .typeDirectory, let type = try? kind(item),
                      type == .typeRegular || type == .typeDirectory else { continue }
                let size = (try? measuredSize(item)) ?? "Unknown"
                matches.append(Match(url: item, size: size))
            }
        }
        try Task.checkCancellation()
        return Report(app: app, size: size, matches: matches, restriction: restriction(for: app))
    }

    func validateForTrash(_ app: AppInfo) throws {
        try Task.checkCancellation()
        guard try describe(app.url) == app else {
            throw QError("The selected app changed. Inspect it again before continuing.")
        }
        if let reason = restriction(for: app) { throw QError(reason) }
        guard try Snapshot(app.url) == app.bundle else { throw QError("The selected app changed. Inspect it again.") }
    }

    func trash(_ app: AppInfo) throws {
        try validateForTrash(app)
        try Task.checkCancellation()
        try fm.trashItem(at: app.url, resultingItemURL: nil)
    }

    // copyfile supports cancellation during a large file as well as between directory entries.
    private func copy(_ source: URL, to staging: URL) throws {
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        let callback: copyfile_callback_t = { _, stage, _, _, _, _ in
            Task.isCancelled || stage == COPYFILE_ERR ? COPYFILE_QUIT : COPYFILE_CONTINUE
        }
        guard copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB),
                                 unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0 else {
            throw QError("Could not prepare the copy.")
        }
        let flags = UInt32(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW)
        if copyfile(source.path, staging.path, state, flags) != 0 {
            let code = errno
            try Task.checkCancellation()
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    // A Finder lock survives copyfile. Only the private clone may be temporarily
    // unlocked, and its descriptor keeps the lock tied to that inode after rename.
    private func unlockCopy(_ staged: URL) throws -> (fd: Int32, flags: UInt32)? {
        var attributes = stat()
        guard lstat(staged.path, &attributes) == 0 else { throw POSIXError(.ENOENT) }
        guard attributes.st_flags & lockFlags != 0 else { return nil }
        let fd = open(staged.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard fchflags(fd, attributes.st_flags & ~lockFlags) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return (fd, attributes.st_flags)
    }

    private func discardStage(_ scratch: URL, original: Snapshot) {
        guard let current = try? Snapshot(scratch), current.sameItem(as: original) else { return }
        do { try fm.removeItem(at: scratch); return } catch {}
        // An interrupted directory copy can already contain locked files and read-only
        // folders. Only adjust our own private copies, never links or their targets.
        guard let items = fm.enumerator(at: scratch, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in items {
            var status = stat()
            guard lstat(file.path, &status) == 0, status.st_uid == geteuid() else { continue }
            let mode = status.st_mode & S_IFMT
            guard mode == S_IFDIR || (mode == S_IFREG && status.st_nlink == 1) else { continue }
            if status.st_flags & lockFlags != 0 { _ = lchflags(file.path, status.st_flags & ~lockFlags) }
            if mode == S_IFDIR { _ = lchmod(file.path, 0o700) }
        }
        try? fm.removeItem(at: scratch)
    }

    private func inTrash(_ url: URL) -> Bool {
        url.pathComponents.contains { [".trash", ".trashes"].contains($0.lowercased()) }
    }

    private func destinationFolder(_ folder: URL) throws -> URL {
        guard Self.local(folder) else { throw QError("Choose a local destination folder in Finder.") }
        guard !inTrash(folder) else { throw QError("Choose a destination folder outside the Trash.") }
        let destination = folder.resolvingSymlinksInPath()
        guard !inTrash(destination) else { throw QError("Choose a destination folder outside the Trash.") }
        guard (try? kind(destination)) == .typeDirectory,
              (try? destination.resourceValues(forKeys: [.isPackageKey]).isPackage) != true else {
            throw QError("Choose a folder, not a file or an app.")
        }
        guard fm.isWritableFile(atPath: destination.path) else {
            throw QError("QUANT can’t write to this destination. Choose a folder you can save files in.")
        }
        return destination
    }

    private func ancestors(of folder: URL) throws -> [Snapshot] {
        var current = folder
        var result: [Snapshot] = []
        while true {
            result.append(try Snapshot(current))
            if current.path == "/" { return result }
            current.deleteLastPathComponent()
        }
    }

    // Validate the entire selection before the first write. Even the first file
    // must not land inside a folder selected later in the same batch.
    func checkDestination(_ folder: URL, for sources: [URL]) throws {
        try Task.checkCancellation()
        let destination = try destinationFolder(folder)
        let parents = try ancestors(of: destination)
        for source in sources {
            try Task.checkCancellation()
            // Report missing or unreadable sources individually during the copy.
            guard Self.local(source), let item = try? Snapshot(source), item.type == .typeDirectory else { continue }
            guard !parents.contains(where: { $0.sameItem(as: item) }) else {
                throw QError("Choose a destination outside the selected folders.")
            }
        }
    }

    private func sourceProblem(_ source: URL) -> QError {
        if inTrash(source) {
            return QError("Can’t read this item in the Trash. Select it in Finder and choose File → Put Back.")
        }
        return QError("Can’t read this source. Reconnect the backup drive or choose an item you can open in Finder.")
    }

    func recover(_ source: URL, to folder: URL) throws -> URL {
        try Task.checkCancellation()
        guard Self.local(source), !["", "/", ".", ".."].contains(source.lastPathComponent) else {
            throw QError("Choose local files or folders from Finder.")
        }
        let destination = try destinationFolder(folder)
        guard let original = try? Snapshot(source) else { throw sourceProblem(source) }
        let type = original.type
        guard type == .typeRegular || type == .typeDirectory else {
            throw QError("Choose a file or folder directly, without using a symbolic link.")
        }
        if type == .typeDirectory {
            guard ![".trash", ".trashes"].contains(source.lastPathComponent.lowercased()),
                  source.deletingLastPathComponent().lastPathComponent.lowercased() != ".trashes",
                  (try? source.resourceValues(forKeys: [.isVolumeKey]).isVolume) != true else {
                throw QError("Select individual items inside the Trash or backup volume.")
            }
            guard try !ancestors(of: destination).contains(where: { $0.sameItem(as: original) }) else {
                throw QError("Choose a destination outside the selected folder.")
            }
        }
        // Stage on the destination volume. Only publish a complete copy, using an exclusive
        // rename so even a concurrent writer or a dangling symlink cannot be overwritten.
        let scratch = destination.appendingPathComponent(".quant-restore-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageID = try Snapshot(scratch)
        defer { discardStage(scratch, original: stageID) }
        let staged = scratch.appendingPathComponent("item")
        do {
            try copy(source, to: staged)
        } catch let error as POSIXError {
            switch error.code {
            case .EACCES, .EPERM, .ENOENT: throw sourceProblem(source)
            case .ENOSPC, .EDQUOT: throw QError("Not enough space. Free up space or choose another destination.")
            case .EROFS: throw QError("The destination is read-only. Choose a writable folder.")
            default: throw error
            }
        }
        try Task.checkCancellation()
        guard try Snapshot(source) == original, try kind(staged) == type else {
            throw QError("The source changed while it was being copied. Try again.")
        }
        let lock = try unlockCopy(staged)
        defer { if let lock { close(lock.fd) } }
        let preferred = destination.appendingPathComponent(source.lastPathComponent, isDirectory: type == .typeDirectory)
        var stem = source.deletingPathExtension().lastPathComponent
        var suffix = source.pathExtension.isEmpty ? "" : "." + source.pathExtension
        var number = 1
        for _ in 1...10000 {
            try Task.checkCancellation()
            let counter = " (\(number))"
            // An unusually long extension can itself exhaust the name budget.
            if number > 1, counter.utf8.count + suffix.utf8.count + stem.prefix(1).utf8.count > 255 {
                stem = source.lastPathComponent
                suffix = ""
            }
            let ending = counter + suffix
            while number > 1, !stem.isEmpty, stem.utf8.count + ending.utf8.count > 255 { stem.removeLast() }
            let name = (stem.isEmpty ? "Restored" : stem) + ending
            let target = number == 1 ? preferred : destination.appendingPathComponent(name, isDirectory: type == .typeDirectory)
            if renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                if nextNumber.count >= 256 { nextNumber.removeAll(keepingCapacity: true) }
                nextNumber[preferred] = number > 1 ? number + 1 : nil
                if let lock, fchflags(lock.fd, lock.flags) != 0 {
                    throw QError("Copied \(target.lastPathComponent), but macOS couldn’t restore its lock. Check the copy in Finder.")
                }
                return target
            }
            let code = errno
            guard code == EEXIST else {
                if code == ENOTSUP { throw QError("This volume doesn’t support safe renaming. Choose another folder.") }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            number = number == 1 ? nextNumber[preferred] ?? 2 : number + 1
        }
        throw QError("No unused file name was available in this folder.")
    }
}
