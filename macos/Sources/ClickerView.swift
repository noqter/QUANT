import AppKit
import SwiftUI

@MainActor
struct AutoClickerView: View {
    @StateObject private var clicker = PointerClicker()
    @State private var speed = "5"
    @State private var unit: ClickRate.Unit = .second
    @State private var limited = false
    @State private var count = "100"
    @State private var granted = QInputAccess.pointer.granted
    @State private var advanced = false

    private func positiveInteger(_ text: String) -> Int? {
        guard text.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(text), value > 0 else { return nil }
        return value
    }

    private var rate: ClickRate? {
        positiveInteger(speed).flatMap { ClickRate(value: $0, unit: unit) }
    }

    private var limit: Int? { limited ? positiveInteger(count) : nil }

    private var validation: String? {
        if rate == nil {
            return unit == .second
                ? "Enter a whole number from 1 to 30 clicks per second."
                : "Enter a whole number from 1 to 1,800 clicks per minute."
        }
        if limited && limit == nil { return "Enter a positive whole number of clicks." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if advanced {
                Button("Back to auto clicker", systemImage: "chevron.left") { advanced = false }
                    .buttonStyle(.link)
                ButtonSequenceView()
            } else {
                settings
                Text("Press Start, then hover over a spot in another app’s window within 3 seconds. Keep the pointer still to repeat left clicks.")
                    .fixedSize(horizontal: false, vertical: true)
                Label("Hold Control or move the pointer to stop clicking.", systemImage: "stop.circle")
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if !granted {
                    QAccessibilitySetup(granted: $granted, access: .pointer)
                }
                actions
                Divider()
                Button("Advanced button sequences", systemImage: "chevron.right") { advanced = true }
                    .buttonStyle(.link).font(.callout).disabled(clicker.busy)
            }
        }
        .onAppear { granted = QInputAccess.pointer.granted }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            granted = QInputAccess.pointer.granted
            if !granted && clicker.busy { clicker.stop() }
        }
        .onDisappear { clicker.stop() }
    }

    private var settings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Clicks").fontWeight(.medium)
                    TextField("5", text: $speed)
                        .accessibilityLabel("Click rate")
                        .frame(width: 72)
                    Picker("Time unit", selection: $unit) {
                        Text("Per second").tag(ClickRate.Unit.second)
                        Text("Per minute").tag(ClickRate.Unit.minute)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 200)
                }
                HStack {
                    Toggle("Stop after", isOn: $limited).toggleStyle(.checkbox)
                    TextField("100", text: $count)
                        .accessibilityLabel("Click limit")
                        .frame(width: 88).disabled(!limited)
                    Text(limit == 1 ? "click" : "clicks").foregroundStyle(.secondary)
                }
                if let validation {
                    Label(validation, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .monospacedDigit().padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(clicker.busy)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if clicker.busy {
                Button("Stop", systemImage: "stop.fill", role: .destructive) { clicker.stop() }
                    .buttonStyle(.borderedProminent).tint(.red)
            } else {
                Button("Start", systemImage: "play.fill") {
                    granted = QInputAccess.pointer.granted
                    guard granted, !clicker.busy, validation == nil, let rate else { return }
                    clicker.start(rate: rate, limit: limit)
                }
                .buttonStyle(.borderedProminent).disabled(!granted || validation != nil)
            }
            if !clicker.status.isEmpty {
                Text(clicker.status).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
