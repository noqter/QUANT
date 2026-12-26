import Foundation

// Only record timestamps in memory. No input events or accessibility access.
@main
@MainActor
enum ClickRateTests {
    static func main() async throws {
        let slow = ClickRate(value: 1, unit: .minute)!
        precondition(slow.interval == .seconds(60))
        precondition(ClickRate(value: 1, unit: .second)!.interval == .seconds(1))
        precondition(ClickRate(value: 90, unit: .minute)!.interval == .seconds(2) / 3)
        for unit in ClickRate.Unit.allCases {
            let maximum = unit == .second ? 30 : 1800
            for value in [Int.min, 0, maximum + 1, Int.max] {
                precondition(ClickRate(value: value, unit: unit) == nil)
            }
            precondition(ClickRate(value: maximum, unit: unit)!.interval == .seconds(1) / 30)
        }

        for limit in [-1, 0] {
            try await slow.run(limit: limit) { _ in preconditionFailure("Unexpected click") }
        }
        let start = ContinuousClock.now
        var calls = [Int]()
        try await slow.run(limit: 1) { calls.append($0) }
        precondition(calls == [1] && ContinuousClock.now - start < .seconds(1))

        try await pacing()
        try await cancellation(slow)
        print("Click rate bounds, intervals, pacing after a stall, limits, errors and cancellation passed.")
    }

    static func pacing() async throws {
        let rate = ClickRate(value: 20, unit: .second)!
        var times = [ContinuousClock.Instant]()
        try await rate.run(limit: 5) { ordinal in
            times.append(.now)
            precondition(ordinal == times.count)
            // Simulate missing several deadlines during a synchronous callback.
            if ordinal == 2 { Thread.sleep(forTimeInterval: 0.16) }
        }
        precondition(times.count == 5)
        for (previous, next) in zip(times, times.dropFirst()) {
            precondition(next - previous >= .milliseconds(38), "Back-to-back callbacks after lag")
        }
        precondition(times[2] - times[1] >= .milliseconds(205))
        precondition(times[4] - times[0] < .seconds(2))

        enum Stop: Error { case requested }
        var calls = [Int]()
        do {
            try await rate.run(limit: nil) { ordinal in
                calls.append(ordinal)
                if ordinal == 2 { throw Stop.requested }
            }
            preconditionFailure("Lost callback error")
        } catch Stop.requested {}
        precondition(calls == [1, 2])
    }

    static func cancellation(_ rate: ClickRate) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await rate.run(limit: nil) { ordinal in
                precondition(ordinal == 1)
                signal.yield(())
            }
        }
        for await _ in started { break }
        signal.finish()
        let stop = ContinuousClock.now
        task.cancel()
        do {
            try await task.value
            preconditionFailure("Cancellation ignored")
        } catch is CancellationError {}
        precondition(ContinuousClock.now - stop < .seconds(1))

        let cancelled = Task {
            try await rate.run(limit: 1) { _ in preconditionFailure("Clicked after cancellation") }
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            preconditionFailure("Pre-existing cancellation ignored")
        } catch is CancellationError {}
    }
}
