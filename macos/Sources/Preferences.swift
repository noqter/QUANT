import AppKit
import SwiftUI
import UniformTypeIdentifiers
import QuickLook

struct MacPreferences: View {
    @ObservedObject var model: MacWorkspace
    @Environment(\.quantGlass) private var glass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var directory = Q.outputDirectory
    @State private var refreshing = UUID()
    private let helpers = [
        ("quant-mac-engine", "QUANT media engine"), ("ffmpeg", "FFmpeg"), ("ffprobe", "FFprobe"),
        ("node", "Node.js for phone pairing"), ("yt-dlp", "Online media"),
        ("soffice", "LibreOffice for Office files")
    ]

    var body: some View {
        VStack(spacing: 0) {
            MacPageBar(title: "Settings") { EmptyView() }
            Form {
                appearance
                outputFolder
                localTools
                about
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: 800)
        }
    }

    private var appearance: some View {
        Section("Appearance") {
            Picker(selection: $model.appearance) {
                ForEach(["System", "Light", "Dark"], id: \.self) { Text($0) }
            } label: {
                Label("Theme", systemImage: "circle.lefthalf.filled")
            }
            .pickerStyle(.segmented)
            Toggle(isOn: $model.glass) {
                Label {
                    Text("Liquid Glass")
                    Text(glassDescription)
                } icon: { Image(systemName: "drop.halffull") }
            }
            Toggle(isOn: $model.compact) {
                Label {
                    Text("Compact tool list")
                    Text("Show tools in a narrow window with a single column.")
                } icon: { Image(systemName: "list.bullet") }
            }
        }
        .toggleStyle(.switch)
    }

    private var glassDescription: String {
        if model.glass && reduceTransparency {
            return "Reduce Transparency is on in macOS. Navigation stays opaque."
        }
        if glass, #unavailable(macOS 26) {
            return "This Mac uses frosted material. Liquid Glass requires macOS 26 or later."
        }
        return "Use translucent surfaces for navigation and floating controls."
    }

    private var outputFolder: some View {
        Section {
            Label(directory.path, systemImage: "folder")
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(directory.path)
            HStack {
                Button("Choose folder…") {
                    Q.pickFolder { folder in
                        guard FileManager.default.isWritableFile(atPath: folder.path) else {
                            model.error = "Choose a folder that you can write to."
                            return
                        }
                        UserDefaults.standard.set(folder.path, forKey: "outputDirectory")
                        directory = Q.outputDirectory
                    }
                }
                Button("Use default") {
                    UserDefaults.standard.removeObject(forKey: "outputDirectory")
                    directory = Q.outputDirectory
                }
                Spacer()
                Button("Open in Finder") { model.showOutput() }
            }
        } header: {
            Text("Output folder")
        } footer: {
            Text("Library shows files in this folder. Changing it leaves earlier exports in place.")
        }
    }

    private var localTools: some View {
        Section {
            ForEach(helpers, id: \.0) { item in
                let exe = Q.executable(item.0)
                let bundled = exe?.path.hasPrefix(Bundle.main.bundleURL.path + "/") ?? false
                toolStatus(item.1, installed: exe != nil, status: exe == nil ? "Not installed" : (bundled ? "Bundled" : "On this Mac"))
                    .help(exe?.path ?? "Optional tool not installed")
            }
            .id(refreshing)
            let bundled = Q.hasStemModels
            toolStatus("Spleeter & ONNX for Voice Split", installed: bundled, status: bundled ? "Bundled" : "Not bundled")
        } header: {
            HStack {
                Text("Local tools")
                Spacer()
                Button("Check again") { refreshing = UUID() }.controlSize(.small)
            }
        } footer: {
            Text("Tools request access to the screen, microphone, system audio or local network when you use them. Review permissions in System Settings → Privacy & Security.")
        }
    }

    private func toolStatus(_ title: String, installed: Bool, status: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                Image(systemName: installed ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(installed ? Color.green : Color.secondary).accessibilityHidden(true)
                Text(status)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var about: some View {
        Section("About QUANT") {
            VStack(alignment: .leading, spacing: 6) {
                Text("macOS Alpha 3.3 · Based on QUANT 1.24.1").font(.headline)
                Text("An independent Apple silicon port of the open-source project by noqter and contributors. The Mac version uses the original catalog, icons and Rust conversion engine. Some tools work differently on macOS.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Link("Original project", destination: URL(string: "https://github.com/noqter/QUANT")!)
                Spacer()
                Button("Licenses") {
                    if let root = Bundle.main.resourceURL {
                        NSWorkspace.shared.open(root.appendingPathComponent("licenses"))
                    }
                }
            }
        }
    }
}

private struct MacResult: Identifiable {
    let url: URL
    let modified: Date
    let bytes: Int
    var id: URL { url }
    var symbol: String {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        return "doc"
    }

    /// Keep scans shallow and bounded even if the user picks a large existing folder.
    static func scan(_ folder: URL) throws -> ([Self], Bool) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) { return ([], false) }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                                          .fileSizeKey, .contentModificationDateKey, .isPackageKey]
        var problem: Error?
        guard let paths = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                       options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                       errorHandler: { _, error in problem = error; return true }) else {
            throw QError("Could not read the output folder.")
        }
        var files: [Self] = []
        var count = 0
        for case let url as URL in paths {
            try Task.checkCancellation()
            count += 1
            if count > 10_000 { break }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true, values.isPackage != true else { paths.skipDescendants(); continue }
            if values.isDirectory == true {
                if paths.level >= 3 { paths.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true, !["tmp", "part", "temp", "download"].contains(url.pathExtension.lowercased()) else { continue }
            files.append(Self(url: url, modified: values.contentModificationDate ?? .distantPast, bytes: values.fileSize ?? 0))
        }
        if let problem, files.isEmpty { throw problem }
        return (Array(files.sorted { $0.modified > $1.modified }.prefix(500)), files.count > 500 || count > 10_000)
    }
}

struct MacLibrary: View {
    @ObservedObject var model: MacWorkspace
    @State private var results: [MacResult] = []
    @State private var query = ""
    @State private var loading = true
    @State private var truncated = false
    @State private var alert: String?
    @State private var refresh = UUID()
    @State private var preview: URL?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MacPageBar(title: "Library") {
                MacSearchField(prompt: "Filter files", query: $query).frame(width: 188)
                Button { refresh = UUID() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                        .frame(width: 34, height: 34).contentShape(Circle())
                }
                .buttonStyle(MacBarButtonStyle()).help("Refresh")
                Button { model.showOutput() } label: {
                    Text("Open folder").padding(.horizontal, 12).frame(height: 34).contentShape(Capsule())
                }
                .buttonStyle(MacBarButtonStyle())
            }
            HStack {
                let path = Q.outputDirectory.path
                Label(path, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(path)
                Spacer()
                if truncated { Text("Recent results only").fixedSize() }
            }
            .foregroundStyle(.secondary).font(.callout)
            .padding(.horizontal, 24).padding(.vertical, 12)
            if loading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if let alert {
                ContentUnavailableView("Cannot read this folder", systemImage: "folder.badge.questionmark", description: Text(alert))
            } else if results.isEmpty {
                ContentUnavailableView("No exported files yet", systemImage: "tray",
                                       description: Text("Files saved to the output folder will appear here."))
            } else {
                let shown = results.filter { query.isEmpty || $0.url.lastPathComponent.localizedStandardContains(query) }
                if shown.isEmpty { ContentUnavailableView.search(text: query) }
                else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(shown) { result in
                                fileRow(result)
                                if result.id != shown.last?.id { Divider().padding(.leading, 40) }
                            }
                        }.padding(.horizontal, 24)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .quickLookPreview($preview)
        .task(id: refresh) {
            loading = true
            alert = nil
            let folder = Q.outputDirectory
            let scan = Task.detached(priority: .userInitiated) { try MacResult.scan(folder) }
            do {
                let list = try await withTaskCancellationHandler(operation: { try await scan.value }, onCancel: { scan.cancel() })
                if Task.isCancelled { return }
                (results, truncated) = list
            } catch {
                if Task.isCancelled { return }
                alert = error.localizedDescription
            }
            loading = false
        }
    }

    private func fileRow(_ result: MacResult) -> some View {
        HStack(spacing: 12) {
            Image(systemName: result.symbol).font(.title2).foregroundStyle(.secondary)
                .frame(width: 28).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(result.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(result.modified.formatted(date: .abbreviated, time: .shortened) + "  ·  " +
                     ByteCountFormatter.string(fromByteCount: Int64(result.bytes), countStyle: .file))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine).help(result.url.path)
            Spacer()
            if ResultFile.canOpen(result.url) {
                Button { preview = result.url } label: { Label("Quick Look", systemImage: "eye") }
                    .labelStyle(.iconOnly).help("Quick Look")
            }
            Button("Show in Finder") { Q.reveal(result.url) }
        }
        .padding(.vertical, 13)
    }
}
