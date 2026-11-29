import Testing
import FlowCore
import FlowSharedModels
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowTestClock
@testable import FlowOperators

@Suite("debounce operator")
struct DebounceTests {
    @Test("debounce suppresses rapid emissions and emits after silence")
    func suppressesRapidEmissions() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<String>(replay: 0)
        let probe = FlowProbe<String>()

        try await ProbeScope.run { scope in
            let tester = scope.probe(
                upstream.asFlow().tap(after: probe)
                    .debounce(for: .milliseconds(300), clock: clock)
            )

            // Wait for the debounce to subscribe before emitting; replay:0
            // drops anything sent before the subscription is live.
            try await upstream.waitForSubscribers(1)

            // After each emit, wait until debounce has registered the value
            // before advancing, so the clock never outruns delivery.
            await upstream.emit("h")
            try await probe.waitForValue { $0 == "h" }
            await clock.advance(by: .milliseconds(100))
            await upstream.emit("he")
            try await probe.waitForValue { $0 == "he" }
            await clock.advance(by: .milliseconds(100))
            await upstream.emit("hel")
            try await probe.waitForValue { $0 == "hel" }

            // Not enough silence yet: debounce is parked on its window timer
            // holding "hel", so it cannot have emitted.
            try #require(await clock.registersSleepers(1), "the sleepers never registered")

            // Advance past the debounce window
            await clock.advance(by: .milliseconds(300))
            try await tester.expectValue("hel")
        }
    }

    @Test("debounce emits immediately after sufficient silence")
    func emitsAfterSilence() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<Int>(replay: 0)
        let probe = FlowProbe<Int>()

        try await ProbeScope.run { scope in
            let tester = scope.probe(
                upstream.asFlow().tap(after: probe)
                    .debounce(for: .seconds(1), clock: clock)
            )

            try await upstream.waitForSubscribers(1)

            await upstream.emit(42)
            // Wait until debounce has registered the value and its clock sleep
            // before advancing, instead of racing them with a real sleep.
            try await probe.waitForValue { $0 == 42 }
            try #require(await clock.registersSleepers(1), "the sleepers never registered")
            await clock.advance(by: .seconds(1))
            try await tester.expectValue(42)
        }
    }

    @Test("debounce restarts the window from a value that arrives while the timer sleeps")
    func valueDuringSleepRestartsWindow() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<String>(replay: 0)
        let probe = FlowProbe<String>()

        try await ProbeScope.run { scope in
            let tester = scope.probe(
                upstream.asFlow().tap(after: probe)
                    .debounce(for: .milliseconds(100), clock: clock)
            )

            try await upstream.waitForSubscribers(1)

            // "a" arrives at 0ms. Once its sleep is registered, the clock task
            // is held off waitForDeadline until the clock reaches 100ms.
            await upstream.emit("a")
            try await probe.waitForValue { $0 == "a" }
            try #require(await clock.registersSleepers(1), "the timer for the first value never registered")

            // "b" arrives at 50ms while the clock task sleeps, so no clock
            // waiter is parked to take its deadline of 150ms.
            await clock.advance(by: .milliseconds(50))
            await upstream.emit("b")
            try await probe.waitForValue { $0 == "b" }

            // Reaching the old deadline must not fire "b". The window restarts,
            // so the timer sleeps again on the deadline of "b".
            await clock.advance(by: .milliseconds(50))
            try #require(
                await clock.registersSleepers(1),
                "the timer fired at the old deadline instead of restarting for the newest value"
            )

            // "c" arrives at 100ms, just after the old deadline of "a". If "b"
            // had wrongly fired at that deadline it would already be downstream
            // and would be the next value received, ahead of "c".
            await upstream.emit("c")
            try await probe.waitForValue { $0 == "c" }
            try #require(await clock.registersSleepers(1), "the timer never registered for the newest value")

            // Step to the stale deadline of "b" (150ms). It must not fire "b"
            // either: "c" replaced it, so the timer sleeps again.
            await clock.advance(by: .milliseconds(50))
            try #require(
                await clock.registersSleepers(1),
                "the timer fired at the deadline of a replaced value"
            )

            // Reach the deadline of "c" (200ms). "c" is the only value that
            // may come out, and it must be the next one received.
            await clock.advance(by: .milliseconds(50))
            try await tester.expectValue("c")
        }
    }

    @Test("debounce on empty flow produces empty flow")
    func emptyUpstream() async throws {
        let clock = TestClock()
        let flow = Flow<Int>.empty
        try await flow.debounce(for: .seconds(1), clock: clock).probing { tester in
            try await tester.expectCompletion()
        }
    }
}
