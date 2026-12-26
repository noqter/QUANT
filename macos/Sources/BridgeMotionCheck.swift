import SwiftUI
import QuartzCore

/// A short, opt-in measurement on the user's actual connection. Only
/// timestamps and counters live here. No pixels, host names or device IDs.
struct BridgeMotionSample {
    static let duration: CFTimeInterval = 10
    let start: CFTimeInterval
    private(set) var updates = 0
    private var last: CFTimeInterval
    private var maximumGap: CFTimeInterval = 0

    init(start: CFTimeInterval) {
        self.start = start
        last = start
    }

    mutating func record(at now: CFTimeInterval) {
        guard now > last, now <= start + Self.duration else { return }
        maximumGap = max(maximumGap, now - last)
        last = now
        updates += 1
    }

    var rate: Double { Double(updates) / Self.duration }
    var longestPause: Int { Int((1000 * max(maximumGap, start + Self.duration - last)).rounded()) }
}

@MainActor
final class BridgeMotionCheck: ObservableObject {
    @Published private(set) var started: CFTimeInterval?
    @Published private(set) var result: String?
    private var measurement: BridgeMotionSample?
    private var timer: Task<Void, Never>?

    func begin() {
        cancel()
        result = nil
        let now = CACurrentMediaTime()
        measurement = BridgeMotionSample(start: now)
        started = now
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(BridgeMotionSample.duration)) } catch { return }
            self?.finish()
        }
    }

    func display(at now: CFTimeInterval) { measurement?.record(at: now) }

    private func finish() {
        guard let sample = measurement else { return }
        result = String(format: "%.1f fps · longest gap %d ms · 10 s", sample.rate, sample.longestPause)
        cancel()
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        started = nil
        measurement = nil
    }
}

/// A moving target beside the preview makes stutter visible without pointing
/// a camera at a person. Animation exists only during a user-started check.
struct BridgeMotionTarget: View {
    let start: CFTimeInterval

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let elapsed = max(0, CACurrentMediaTime() - start)
            let seconds = max(0, Int(ceil(BridgeMotionSample.duration - elapsed)))
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Motion test", systemImage: "scope").fontWeight(.semibold)
                    Spacer()
                    Text("\(seconds) s").monospacedDigit()
                }
                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let radius = min(size.width, size.height) / 2 - 11
                    for i in 0..<24 {
                        let angle = Double(i) * .pi / 12
                        let x = center.x + cos(angle) * radius
                        let y = center.y + sin(angle) * radius
                        let mark: CGFloat = i.isMultiple(of: 6) ? 5 : 2
                        context.fill(Path(ellipseIn: CGRect(x: x - mark, y: y - mark, width: 2 * mark, height: 2 * mark)),
                                     with: .color(.white.opacity(0.65)))
                    }
                    let phase = elapsed * .pi
                    let x = center.x + cos(phase) * radius
                    let y = center.y + sin(phase) * radius
                    context.fill(Path(ellipseIn: CGRect(x: x - 11, y: y - 11, width: 22, height: 22)),
                                 with: .color(.mint))
                    context.draw(Text(String(format: "%04.1f", elapsed)).font(.title2.monospacedDigit().bold()).foregroundColor(.white), at: center)
                }
                Text("Aim the phone at this dot.").font(.callout)
            }
            .foregroundStyle(.white).padding(14)
            .background(Color(red: 0.035, green: 0.115, blue: 0.145), in: RoundedRectangle(cornerRadius: 8))
        }
        .accessibilityLabel("Moving target for the ten-second camera check")
    }
}
