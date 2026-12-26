import AppKit
import SwiftUI

@MainActor private final class MacDelegate: NSObject, NSApplicationDelegate {
    private var closing = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !closing else { return .terminateLater }
        closing = true
        SystemDisplayAdjustment.shared.restore()
        Task { @MainActor in
            async let jobs: Void = Q.prepareForQuit()
            async let downloads: Void = DownloadPanel.prepareForQuit()
            await MicPanel.prepareForQuit()
            _ = await (jobs, downloads)
            // An active capture owns the reply until its output is closed.
            if CapturePanel.applicationShouldTerminate(sender) == .terminateNow {
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        SystemDisplayAdjustment.shared.restore()
        QLimitedDownload.cleanupForTermination()
    }
}

@main
struct QuantMacApp: App {
    @NSApplicationDelegateAdaptor(MacDelegate.self) private var appDelegate
    @StateObject private var model = MacWorkspace()

    init() {
        let arguments = CommandLine.arguments
        if arguments.contains("--check-package") || arguments.contains("--list-tools") {
            do {
                let catalog = try MacCatalog.bundled.get()
                let missing = catalog.tools.filter { $0.panel == nil || catalog.icons[$0.id] == nil }
                guard missing.isEmpty else { throw QError("Missing tools or icons: " + missing.map(\.id).joined(separator: ", ")) }
                if arguments.contains("--list-tools") {
                    for tool in catalog.tools { print([tool.id, tool.title, tool.panel?.rawValue ?? "", tool.info ?? ""].joined(separator: "\t")) }
                } else {
                    print("QUANT macOS Alpha 3.3 · \(catalog.tools.count) catalog entries · \(MacPanel.allCases.count) native panels")
                    for name in ["quant-mac-engine", "ffmpeg", "ffprobe", "yt-dlp", "node", "soffice"] {
                        let found = Q.executable(name)
                        print("\(name): \(found?.path ?? "optional, not installed")")
                        if name == "quant-mac-engine", found == nil { throw QError("The Rust helper is missing.") }
                    }
                    print("Spleeter + ONNX: " + (Q.hasStemModels ? "bundled" : "not bundled"))
                    guard let ui = Bundle.main.resourceURL?.appendingPathComponent("ui"),
                          ["mark.png", "mobile.html", "bridge.cjs", "mac-camera.js", "mac-mirror.js"].allSatisfy({ FileManager.default.fileExists(atPath: ui.appendingPathComponent($0).path) })
                    else { throw QError("Missing UI resources.") }
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
        }
    }

    var body: some Scene {
        Window("QUANT", id: "main") {
            MacRootView(model: model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultSize(width: 1060, height: 720)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.go(.settings) }.keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button("Search Tools") { model.search() }.keyboardShortcut("k")
                Button("Open Output Folder") { model.showOutput() }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandMenu("Navigate") {
                Button("Back to List") { model.selected = nil }.keyboardShortcut("[").disabled(model.selected == nil)
                Divider()
                Button("All Tools") { model.go(.tools) }.keyboardShortcut("1")
                Button("Favorites") { model.go(.favorites) }.keyboardShortcut("2")
                Button("Recent") { model.go(.recent) }.keyboardShortcut("3")
                Button("Library") { model.go(.library) }.keyboardShortcut("4")
                Divider()
                Button("Toggle Favorite") { if let tool = model.selected { model.toggle(tool) } }
                    .keyboardShortcut("d").disabled(model.selected == nil)
                Button("Compact List") { model.compact.toggle() }.keyboardShortcut("l", modifiers: [.command, .shift])
                Toggle("Liquid Glass", isOn: $model.glass)
            }
            CommandGroup(replacing: .help) {
                Link("QUANT Project", destination: URL(string: "https://github.com/noqter/QUANT")!)
            }
        }
    }
}
