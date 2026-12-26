import Foundation

// Synthetic app identities and an injected clock only. No AX or input events.
@main
enum ClickerFlowTests {
    @MainActor static func main() async throws {
        let own: pid_t = 12
        func allowed(_ id: String?, _ pid: pid_t = 18, _ regular: Bool = true) -> Bool {
            ClickAppPolicy.allows(bundle: id, pid: pid, current: own, regular: regular)
        }
        precondition(allowed("test.counter"))
        precondition(!allowed(nil) && !allowed("") && !allowed("test.counter", own))
        precondition(!allowed("test.counter", -1) && !allowed("test.counter", 18, false))
        for name in ["SystemPreferences", "SystemSettings", "SecurityAgent", "LoginWindow", "Passwords", "KeychainAccess"] {
            precondition(!allowed("com.apple." + name))
        }

        try await activation()
        try await demo()
        try await editedSequence()
        print("clicker: app exclusions, focus handoff and timeout, demo timing and cancellation, edited sequence and window lock passed.")
    }

    @MainActor static func activation() async throws {
        var elapsed = 0
        let pause: (Int) async throws -> Void = { elapsed += $0 }
        // The window server may briefly report no frontmost app, then an
        // app that isn't active yet. Neither should consume countdown time.
        try await ClickAppPolicy.waitForFocus(target: 17, own: 12, frontmost: {
            elapsed == 0 ? 12 : elapsed == 80 ? nil : 17
        }, active: { elapsed >= 240 }, pause: pause)
        var countdown = [Int]()
        try await SystemClickPlan.countdown(pause: pause) { _ in countdown.append(elapsed) }
        precondition(countdown == [240, 1240, 2240, 3240, 4240] && elapsed == 5240)

        elapsed = 0
        do {
            try await ClickAppPolicy.waitForFocus(target: 17, own: 12, frontmost: { 12 },
                                                   active: { false }, pause: pause)
            preconditionFailure("An inactive app was accepted.")
        } catch is QError {}
        precondition(elapsed == 2000)

        elapsed = 0
        do {
            try await ClickAppPolicy.waitForFocus(target: 17, own: 12,
                frontmost: { elapsed == 0 ? 12 : 42 }, active: { true }, pause: pause)
            preconditionFailure("An app switch was ignored.")
        } catch is CancellationError {}
        precondition(elapsed == 80)
    }

    @MainActor static func demo() async throws {
        let live = ClickSettings()
        var demo = live
        precondition(live.summary(buttons: 1) == "3 clicks" && live.intervalMS == 1000)
        demo.cycles = 4
        for delay in [500, 1000, 2000] {
            demo.intervalMS = delay
            let plan = try demo.plan(buttons: 1)
            var elapsed = 0, times = [Int]()
            try await plan.forEachClick(pause: { elapsed += $0 }) { step, index in
                precondition(step == times.count + 1 && index == 0)
                times.append(elapsed)
            }
            precondition(times == [0, delay, 2 * delay, 3 * delay])
        }
        precondition(live.cycles == 3 && live.intervalMS == 1000)
        let interrupted = Task {
            var counter = 0
            let plan = try demo.plan(buttons: 1)
            do {
                try await plan.forEachClick(pause: { _ in withUnsafeCurrentTask { $0?.cancel() } }) { step, _ in
                    counter = step
                }
                preconditionFailure("Demo resumed after Stop.")
            } catch is CancellationError {}
            return counter
        }
        let count = try await interrupted.value
        precondition(count == 1)
    }

    @MainActor static func editedSequence() async throws {
        var settings = ClickSettings(cycles: 30)
        for buttons in 1...6 {
            settings.limit(to: buttons)
            let plan = try settings.plan(buttons: buttons)
            precondition(plan.order.count == (30 / buttons) * buttons)
        }
        settings.limit(to: 1)
        precondition(settings.cycles == 5, "Removing a target increased its repeat count.")
        precondition(settings.summary(buttons: 2) == "2 × 5 = 10 clicks")

        typealias Target = SystemClickTarget<NSObject>
        let target = Target(point: .zero, windowNumber: 3, pid: 18, appName: "Demo", label: "+1",
                            window: NSObject(), button: NSObject())
        let replaced = Target(point: .zero, windowNumber: 3, pid: 18, appName: "Demo", label: "+1",
                              window: NSObject(), button: target.button)
        let plan = try settings.plan(buttons: 1)
        var presses = 0
        do {
            try await plan.execute([target], pause: { _ in }, read: { _ in presses == 0 ? target : replaced },
                                   validate: {}, update: { _ in }, press: { _ in presses += 1 })
            preconditionFailure("A replacement window received a press.")
        } catch is QError {}
        precondition(presses == 1)
    }
}
