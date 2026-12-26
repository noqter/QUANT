struct ClickRate {
    enum Unit: String, CaseIterable {
        case second, minute

        fileprivate var seconds: Int { self == .second ? 1 : 60 }
    }

    let value: Int
    let unit: Unit

    init?(value: Int, unit: Unit) {
        guard (1...(30 * unit.seconds)).contains(value) else { return nil }
        self.value = value
        self.unit = unit
    }

    var interval: Duration { .seconds(unit.seconds) / value }

    @MainActor
    func run(limit: Int?, click: (Int) throws -> Void) async throws {
        let count = limit ?? Int.max
        guard count > 0 else { return }
        let clock = ContinuousClock()
        let period = interval
        let jitter = min(period / 4, .milliseconds(10))
        var deadline = clock.now
        for ordinal in 1...count {
            try Task.checkCancellation()
            // Keep the original cadence through small timer delays, but start
            // a new period after a late wake instead of catching up in bursts.
            let start = clock.now
            if start - deadline > jitter { deadline = start }
            try click(ordinal)
            if ordinal == count { return }

            deadline += period
            let now = clock.now
            if now >= deadline { deadline = now + period }
            try await clock.sleep(until: deadline, tolerance: .milliseconds(1))
        }
    }
}
