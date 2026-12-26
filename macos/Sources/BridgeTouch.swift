import AppKit
import ApplicationServices
import Carbon.HIToolbox
import IOKit.hidsystem

/// The phone can request named actions only. It never supplies a virtual key
/// code, keyboard shortcut, system event, command, or absolute click target.
enum BridgeAction: Equatable {
    case move(Int, Int), click(Bool), wheel(Int32), key(CGKeyCode), media(Int), text(String)

    init?(_ request: BridgeInput, typing: Bool) {
        switch request.k {
        case "move":
            guard let x = request.x, let y = request.y else { return nil }
            self = .move(max(-300, min(x, 300)), max(-300, min(y, 300)))
        case "left": self = .click(false)
        case "right": self = .click(true)
        case "up": self = .wheel(2)
        case "down": self = .wheel(-2)
        case "play": self = .media(Int(NX_KEYTYPE_PLAY))
        case "prev": self = .media(Int(NX_KEYTYPE_PREVIOUS))
        case "next": self = .media(Int(NX_KEYTYPE_NEXT))
        case "more": self = .media(Int(NX_KEYTYPE_SOUND_UP))
        case "less": self = .media(Int(NX_KEYTYPE_SOUND_DOWN))
        default:
            guard typing else { return nil }
            switch request.k {
            case "back": self = .key(CGKeyCode(kVK_PageUp))
            case "forward": self = .key(CGKeyCode(kVK_PageDown))
            case "cursorLeft": self = .key(CGKeyCode(kVK_LeftArrow))
            case "cursorRight": self = .key(CGKeyCode(kVK_RightArrow))
            case "space": self = .key(CGKeyCode(kVK_Space))
            case "erase": self = .key(CGKeyCode(kVK_Delete))
            case "delete": self = .key(CGKeyCode(kVK_ForwardDelete))
            case "text":
                guard let text = request.text, !text.isEmpty, text.utf16.count <= 400,
                      text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
                self = .text(text)
            default: return nil
            }
        }
    }
}

@MainActor
final class BridgeTouch {
    private var nextAction = 0.0

    enum Block: Equatable {
        case secureInput, modifiers
        var reason: String {
            switch self {
            case .secureInput: return "Input paused. Leave the password field or turn off secure keyboard entry in the active app."
            case .modifiers: return "Input paused. Release ⌘, ⌥, Control or Fn on the Mac."
            }
        }
    }

    static var currentBlock: Block? {
        block(secure: IsSecureEventInputEnabled(), flags: CGEventSource.flagsState(.combinedSessionState))
    }

    static func block(secure: Bool, flags: CGEventFlags) -> Block? {
        if secure { return .secureInput }
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskSecondaryFn]
        return flags.intersection(modifiers).isEmpty ? nil : .modifiers
    }

    // Keep approval, secure-input and rate checks separate from event posting.
    func allowed(_ request: BridgeInput, typing: Bool, now: Double, secure: Bool, flags: CGEventFlags) -> BridgeAction? {
        guard Self.block(secure: secure, flags: flags) == nil,
              let action = BridgeAction(request, typing: typing) else { return nil }
        if case .move = action { return action }
        guard now >= nextAction else { return nil }
        switch action {
        case .text: nextAction = now + 0.5
        case .media: nextAction = now + 0.15
        default: nextAction = now + 0.07
        }
        return action
    }

    func apply(_ request: BridgeInput, typing: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let action = allowed(request, typing: typing, now: now, secure: IsSecureEventInputEnabled(),
                                   flags: CGEventSource.flagsState(.combinedSessionState)) else { return }
        Self.emit(action, now: now, cursor: { CGEvent(source: nil)?.location }) { $0.post(tap: .cghidEventTap) }
    }

    /// The test sink receives the same native events without posting input.
    static func emit(_ action: BridgeAction, now: Double, cursor: () -> CGPoint?, post: (CGEvent) -> Void) {
        func press(_ key: CGKeyCode, unicode: [UniChar] = []) {
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { continue }
                event.flags = []
                if !unicode.isEmpty {
                    event.keyboardSetUnicodeString(stringLength: unicode.count, unicodeString: unicode)
                }
                post(event)
            }
        }
        switch action {
        case .move(let dx, let dy):
            guard let position = cursor() else { return }
            let point = CGPoint(x: position.x + CGFloat(dx), y: position.y + CGFloat(dy))
            guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else { return }
            event.flags = []
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
            post(event)
        case .click(let secondary):
            guard let point = cursor() else { return }
            let button: CGMouseButton = secondary ? .right : .left
            let events: [CGEventType] = secondary ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
            for type in events {
                guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { continue }
                event.flags = []
                event.setIntegerValueField(.mouseEventClickState, value: 1)
                post(event)
            }
        case .wheel(let delta):
            if let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0) {
                event.flags = []
                post(event)
            }
        case .key(let key): press(key)
        case .text(let text):
            // Preserve surrogate pairs and stay below the per-event Unicode limit.
            var chunk = [UniChar]()
            for scalar in text.unicodeScalars {
                if chunk.count + scalar.utf16.count > 16 {
                    press(0, unicode: chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
                chunk.append(contentsOf: scalar.utf16)
            }
            if !chunk.isEmpty { press(0, unicode: chunk) }
        case .media(let key):
            for state in [0xA00, 0xB00] {
                let event = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                               modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)),
                                               timestamp: now, windowNumber: 0, context: nil, subtype: 8,
                                               data1: (key << 16) | state, data2: -1)
                if let native = event?.cgEvent { post(native) }
            }
        }
    }
}

extension BridgeTouch {
    static func testMotion() async -> String {
        func canMove() -> Bool {
            NSApp.isActive && NSEvent.pressedMouseButtons == 0 &&
                currentBlock == nil && QInputAccess.pointer.granted
        }
        let stopped = "Check access and keep the mouse still."
        guard canMove(), let start = CGEvent(source: nil)?.location else { return stopped }
        let probe = BridgeTouch()
        for delta in [12, -12] {
            guard !Task.isCancelled, canMove() else { return stopped }
            probe.apply(BridgeInput(k: "move", x: delta, y: 0, text: nil), typing: false)
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return stopped }
            let target = CGPoint(x: start.x + (delta > 0 ? 12 : 0), y: start.y)
            guard let actual = CGEvent(source: nil)?.location,
                  abs(actual.x - target.x) < 1, abs(actual.y - target.y) < 1 else { return stopped }
        }
        return "Pointer moved and returned."
    }
}
