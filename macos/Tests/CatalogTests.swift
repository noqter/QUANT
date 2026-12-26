// Cross-panel checks run without presenting windows or triggering a capture.
import SwiftUI
import AppKit

@main @MainActor enum CatalogTests {
    // Exercise the same control and target/action as the two panels, entirely
    // in memory. No real key events, permissions or device input are required.
    static func steppedSliders() {
        let scales: [(ClosedRange<Double>, Double)] = [
            (-20...24, 1), (-12...12, 1), (0...45, 1), (0...100, 1), (-100...100, 1), (0.6...1.8, 0.01)
        ]
        for (range, step) in scales {
            let slider = QStepControl()
            let low = range.lowerBound, high = range.upperBound
            var value = low
            slider.configure("Amount", range: range, step: step, unit: "dB", value: low) { value = $0 }
            precondition(slider.numberOfTickMarks == 0 && slider.accessibilityRole() == .slider)
            precondition(slider.accessibilityLabel() == "Amount")
            precondition(slider.accessibilityMinValue() as? Double == low && slider.accessibilityMaxValue() as? Double == high)
            let steps = Int(((high - low) / step).rounded())
            for index in 1...steps {
                precondition(slider.adjust(.upArrow))
                precondition(abs(value - (low + Double(index) * step)) < 1e-8)
            }
            precondition(slider.accessibilityPerformIncrement() && value == high)
            for _ in 1...steps { precondition(slider.accessibilityPerformDecrement()) }
            precondition(value == low && slider.adjust(.downArrow) && value == low)
            slider.setAccessibilityValue(low + 1.6 * step)
            precondition(abs(value - (low + 2 * step)) < 1e-8)
            precondition(slider.accessibilityValue() as? Double == value)
            precondition(slider.accessibilityValueDescription()?.hasSuffix("dB") == true)
            slider.doubleValue = low + 4.4 * step
            precondition(slider.sendAction(slider.action, to: slider.target))
            precondition(abs(value - (low + 4 * step)) < 1e-8)
            let previous = value
            precondition(slider.adjust(.leftArrow) && slider.adjust(.rightArrow) && value == previous)
            slider.isEnabled = false
            slider.setAccessibilityValue(high)
            precondition(!slider.accessibilityPerformIncrement() && value == previous)
        }
    }

    // A borderless window misses the titlebar strip where scrolling cards
    // used to reappear above the header. Exercise the real clip view locally.
    static func fixedHeader(_ model: MacWorkspace) async throws {
        let size = model.mini ? CGSize(width: 365, height: 530) : CGSize(width: 865, height: 720)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.ignoresMouseEvents = true
        defer { window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: MacRootView(model: model))
        host.sizingOptions = []
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        precondition(!window.isVisible && host.isFlipped && host.safeAreaInsets.top > 0)

        func views(_ view: NSView) -> [NSView] {
            if view.isHidden { return [] }
            if view is NSScrollView { return [view] }
            return [view] + view.subviews.flatMap(views)
        }
        let chrome = views(host)
        guard let scroll = chrome.compactMap({ $0 as? NSScrollView }).first else { throw QError("Missing scroll view") }
        func frame(_ view: NSView) -> CGRect { view.convert(view.bounds, to: host) }
        let viewport = frame(scroll.contentView)
        // SwiftUI buttons expose their focus rings instead of NSButton.
        let controls = chrome.filter {
            !($0 is NSScrollView) && ($0 is NSControl || !$0.focusRingMaskBounds.isEmpty)
                && frame($0).minX >= viewport.minX && !frame($0).isEmpty
        }
        let header = controls.map(frame)
        precondition(!header.isEmpty && header.allSatisfy { $0.maxY <= viewport.minY }, "Scroll view overlaps header")
        let start = scroll.contentView.bounds.origin
        scroll.contentView.scroll(to: CGPoint(x: start.x, y: start.y + viewport.height / 2))
        scroll.reflectScrolledClipView(scroll.contentView)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        precondition(scroll.contentView.bounds.minY > start.y && frame(scroll.contentView) == viewport)
        precondition(controls.map(frame) == header && !window.isVisible, "Header moved while scrolling")
    }

    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        steppedSliders()
        let catalog = try MacCatalog.bundled.get()
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "ui/en.json"))) as! [[String: Any]]
        let active = raw.filter { ($0["disabled"] as? Bool) != true }.compactMap { $0["id"] as? String }
        precondition(Set(catalog.tools.map(\.id)) == Set(active))
        precondition(catalog.tools.count == active.count)
        precondition(Set(catalog.tools.compactMap(\.panel)) == Set(MacPanel.allCases))
        let workspace = MacWorkspace()
        precondition(workspace.visible.count == active.count)
        // A single search command has to reach the new browser when the
        // previous page didn't have a tool search field.
        for location in [MacLocation.settings, .library, .favorites, .recent] {
            workspace.go(location)
            workspace.search()
            precondition(workspace.location == .tools && workspace.selected == nil && workspace.focusSearch > 0)
            let firstRequest = workspace.focusSearch
            workspace.search()
            precondition(workspace.focusSearch != firstRequest)
        }
        workspace.selected = catalog.tools.first
        workspace.search()
        precondition(workspace.selected == nil && workspace.focusSearch > 0)
        workspace.go(.tools)
        precondition(workspace.focusSearch == 0)
        for tool in catalog.tools {
            workspace.query = "  " + tool.title.lowercased().replacingOccurrences(of: " ", with: "  ") + "  "
            precondition(workspace.visible.first?.id == tool.id, "Return must open " + tool.title)
            workspace.query = tool.id
            precondition(workspace.visible.first?.id == tool.id, "Search by ID: " + tool.id)
        }
        workspace.query = "Video to GIF"
        precondition(workspace.visible.first?.id == "gif")
        workspace.filter = "images"
        precondition(workspace.visible.allSatisfy { $0.category == "images" })
        workspace.go(.tools)
        for (search, id) in [("QR Code", "qr"), ("Translate", "translate"), ("OCR", "ocr"),
                             ("papierkorb", "restore"), ("JSON", "json"), ("BildschirmaufNAHME", "capture")] {
            workspace.query = search
            precondition(workspace.visible.contains(where: { $0.id == id }), search)
        }
        // Return should open the tool even when the visible title is English.
        for (search, id) in [("Handykamera", "wificam"), ("Handy Kamera", "wificam"),
                             ("Kamera", "wificam"), ("iPhone Kamera", "wificam"),
                             ("Handy als Webcam", "wificam"), ("Handymikrofon", "wifimic"),
                             ("Bildschirm spiegeln", "second"), ("Bilder pro Sekunde", "fps"),
                             ("WLAN Lautsprecher", "speaker"), ("Handy Maus", "touchpad"),
                             ("Auto Klicker", "clicker"), ("Bildschirmfarben", "display"),
                             ("Gelöschte Dateien", "restore"), ("Übersetzung", "translate"), ("Bild kleiner", "resize")] {
            workspace.query = search
            precondition(workspace.visible.first?.id == id, "Unexpected first result for " + search)
        }
        workspace.query = ""
        var grouped = 0
        for category in ["online", "images", "media", "other"] {
            workspace.filter = category
            grouped += workspace.visible.count
            precondition(!workspace.visible.isEmpty && workspace.visible.allSatisfy { $0.category == category })
        }
        precondition(grouped == catalog.tools.count)
        workspace.go(.tools)
        let output = Q.outputDirectory
        let first = try Q.uniqueOutput("../Test/unsafe:name", ext: "txt")
        let second = try Q.uniqueOutput("../Test/unsafe:name", ext: "txt")
        precondition(first != second && first.deletingLastPathComponent().standardizedFileURL == output.standardizedFileURL)
        try Data("QUANT sample".utf8).write(to: first, options: .withoutOverwriting)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: first)
        defer { try? FileManager.default.removeItem(at: second); try? FileManager.default.removeItem(at: first) }
        precondition(ResultFile.canOpen(first))
        precondition(!ResultFile.canOpen(second))
        precondition(!ResultFile.canOpen(URL(fileURLWithPath: "/bin/echo")))
        precondition(!ResultFile.canOpen(URL(string: "https://example.org/file.pdf")!))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.path)
        precondition(!ResultFile.canOpen(first))
        let echoed = try await Q.run("/bin/echo", ["test with spaces & ' symbols"])
        precondition(echoed == "test with spaces & ' symbols")
        let task = Task { try await Q.run("/bin/sleep", ["20"]) }
        try await Task.sleep(for: .milliseconds(50))
        let cancelStart = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; throw QError("Subprocess cancellation failed.") }
        catch is CancellationError {}
        precondition(ContinuousClock.now - cancelStart < .seconds(5))

        let args = CommandLine.arguments
        let directory = args.firstIndex(of: "--snapshots").map { URL(fileURLWithPath: args[$0 + 1], isDirectory: true) }
        var bounds = CGRect(x: 0, y: 0, width: 865, height: 610)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        func render(_ id: String, _ dark: Bool, save: Bool) async throws {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.appearance = appearance
            let root = MacRootView(model: workspace)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: bounds.width, height: bounds.height)
            let hosting = NSHostingView(rootView: root)
            window.contentView = hosting
            hosting.appearance = appearance
            hosting.frame = bounds
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(save ? 42 : 5))
            hosting.layoutSubtreeIfNeeded()
            guard let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { throw QError("Could not render " + id) }
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            precondition(bitmap.pixelsWide >= Int(bounds.width) && bitmap.pixelsHigh >= Int(bounds.height))
            if let directory, save {
                let name = id + (dark ? "-dark" : "-light") + ".png"
                try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
            }
            window.contentView = nil
        }

        for location in MacLocation.allCases {
            workspace.go(location)
            try await render("page-" + location.rawValue, true, save: directory != nil)
        }
        workspace.go(.tools)
        for (i, tool) in catalog.tools.enumerated() {
            guard tool.panel != nil, let icon = ToolArtwork.icon(tool.id), icon.isValid else { throw QError("Missing panel or icon " + tool.id) }
            workspace.selected = tool
            try await render(tool.id, i % 2 == 0, save: directory != nil)
        }
        bounds.size = CGSize(width: 365, height: 530)
        window.setContentSize(bounds.size)
        workspace.compact = true
        for location in [MacLocation.tools, .favorites, .recent] {
            workspace.go(location)
            precondition(workspace.mini)
            try await render("mini-" + location.rawValue, true, save: directory != nil)
        }
        workspace.selected = catalog.tools.first
        precondition(!workspace.mini)
        workspace.go(.library)
        precondition(!workspace.mini)
        workspace.compact = false
        bounds.size = CGSize(width: 960, height: 670)
        window.setContentSize(bounds.size)
        workspace.go(.tools)
        workspace.glass = true
        precondition(UserDefaults.standard.bool(forKey: "liquidGlass"))
        precondition(workspace.showsGlass(reduceTransparency: false))
        precondition(!workspace.showsGlass(reduceTransparency: true))
        for dark in [true, false] {
            try await render("glass-Tools", dark, save: directory != nil)
        }
        workspace.go(.settings)
        try await render("glass-Settings", true, save: directory != nil)
        workspace.go(.tools)
        workspace.selected = catalog.tools.first
        try await render("glass-Recording", true, save: directory != nil)
        workspace.glass = false
        precondition(!UserDefaults.standard.bool(forKey: "liquidGlass"))
        precondition(!workspace.showsGlass(reduceTransparency: false))
        for glass in [true, false] {
            workspace.glass = glass
            workspace.go(.tools)
            try await fixedHeader(workspace)
            workspace.compact = true
            try await fixedHeader(workspace)
            workspace.compact = false
            workspace.selected = catalog.tools.first { $0.id == "symbols" }!
            try await fixedHeader(workspace)
        }
        let pending = [Task { try await Q.run("/bin/sleep", ["15"]) }, Task { try await Q.run("/bin/sleep", ["20"]) }]
        try await Task.sleep(for: .milliseconds(100))
        let beforeQuit = ContinuousClock.now
        await Q.prepareForQuit()
        for job in pending {
            do { _ = try await job.value; throw QError("Process continued past quit.") }
            catch is CancellationError {}
        }
        precondition(ContinuousClock.now - beforeQuit < .seconds(5))
        do { _ = try await Q.run("/bin/echo", ["late"]); throw QError("Late process started.") }
        catch is CancellationError {}
        print("Rendered \(catalog.tools.count) active tools and \(MacLocation.allCases.count) sections. Icons, search, categories, paths, opening exports, subprocess cancellation and shutdown passed.")
    }
}
