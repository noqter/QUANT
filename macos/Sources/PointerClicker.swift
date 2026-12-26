import AppKit
import Combine
import CoreGraphics

@MainActor
final class PointerClicker: NSObject, ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var status = "" {
        didSet { label?.stringValue = status }
    }

    private struct Target {
        let point: CGPoint
        let window: Int
        let app: NSRunningApplication
    }

    private var target: Target?
    private var runner: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var heartbeat = ContinuousClock.now
    private var panel: NSPanel?
    private weak var label: NSTextField?

    func start(rate: ClickRate, limit: Int?) {
        guard !busy else { return }
        guard limit.map({ $0 > 0 }) ?? true else { status = "Enter a positive click count."; return }
        guard QInputAccess.pointer.granted else { status = "Allow pointer clicks in System Settings."; return }
        guard let screen = NSScreen.main else { status = "No display available."; return }
        busy = true
        showPanel(on: screen)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            center.addObserver(self, selector: #selector(interrupted(_:)), name: name, object: nil)
        }
        heartbeat = .now
        monitor = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(35), tolerance: .milliseconds(2))
                    guard let self else { return }
                    try self.validate()
                    self.heartbeat = .now
                }
            } catch {
                if !Task.isCancelled { self?.finish(error.localizedDescription) }
            }
        }
        runner = Task {
            do {
                let start = ContinuousClock.now
                for second in 0..<3 {
                    try validate()
                    status = "Hover over another app · \(3 - second) s"
                    try await ContinuousClock().sleep(until: start + .seconds(second + 1))
                }
                try validate()
                target = try capture()
                try await rate.run(limit: limit) { ordinal in
                    try postClick()
                    status = limit.map { "Sent \(ordinal) of \($0) clicks" } ?? "Clicks sent · \(ordinal)"
                }
                try Task.checkCancellation()
                finish("Completed · \(status)")
            } catch {
                if !Task.isCancelled { finish(error.localizedDescription) }
            }
        }
    }

    @objc func stop() {
        if busy { finish("Stopped.") }
    }

    @objc private func interrupted(_ note: Notification) { stop() }

    private func finish(_ message: String) {
        runner?.cancel()
        monitor?.cancel()
        runner = nil
        monitor = nil
        target = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        panel?.orderOut(nil)
        panel = nil
        status = message
        busy = false
    }

    private func validate() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now - heartbeat < .milliseconds(500) else {
            throw QError("Stopped after an unexpected delay.")
        }
        guard !NSEvent.modifierFlags.contains(.control) else { throw QError("Stopped.") }
        guard let panel, panel.isVisible, !NSApp.isHidden,
              target == nil || panel.occlusionState.contains(.visible) else {
            throw QError("The Stop control was hidden.")
        }
        if let target {
            let p = NSEvent.mouseLocation
            guard hypot(p.x - target.point.x, p.y - target.point.y) <= 6 else {
                throw QError("Stopped because the pointer moved.")
            }
            guard !target.app.isTerminated, window(at: p) == target.window else {
                throw QError("Stopped because the target window changed.")
            }
        }
    }

    private func window(at point: CGPoint) -> Int {
        NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
    }

    private func capture() throws -> Target {
        let point = NSEvent.mouseLocation
        let number = window(at: point)
        guard number > 0, let id = CGWindowID(exactly: number),
              let entries = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
              let info = entries.first, info[kCGWindowLayer as String] as? Int == 0,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let app = NSRunningApplication(processIdentifier: pid), ClickAppPolicy.allows(app) else {
            throw QError("Hover over a standard window in another app and try again.")
        }
        return Target(point: point, window: number, app: app)
    }

    private func postClick() throws {
        try validate()
        guard QInputAccess.pointer.granted else { throw QError("Pointer click access was lost.") }
        guard NSEvent.pressedMouseButtons == 0 else { throw QError("Stopped because a mouse button is down.") }
        let current = try capture()
        guard let target, current.window == target.window, current.app == target.app,
              let top = NSScreen.screens.first?.frame.maxY else {
            throw QError("Stopped because the target window changed.")
        }
        // AppKit uses the bottom left of the primary display, Quartz the top left.
        let location = CGPoint(x: current.point.x, y: top - current.point.y)
        guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                 mouseCursorPosition: location, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                               mouseCursorPosition: location, mouseButton: .left) else {
            throw QError("Couldn’t create a pointer click.")
        }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        up.setIntegerValueField(.mouseEventClickState, value: 1)
        try validate()
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    private func showPanel(on screen: NSScreen) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 364, height: 68),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "QUANT Auto clicker"
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 14, y: 37, width: 244, height: 20)
        let hint = NSTextField(labelWithString: "Hold Control to stop")
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 14, y: 13, width: 244, height: 20)
        let button = NSButton(title: "Stop", target: self, action: #selector(stop))
        button.frame = NSRect(x: 260, y: 17, width: 92, height: 34)
        for view in [label, hint, button] as [NSView] { panel.contentView?.addSubview(view) }
        self.label = label
        self.panel = panel
        let area = screen.visibleFrame.insetBy(dx: 14, dy: 14)
        panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width, y: area.maxY))
        panel.orderFrontRegardless()
    }
}
