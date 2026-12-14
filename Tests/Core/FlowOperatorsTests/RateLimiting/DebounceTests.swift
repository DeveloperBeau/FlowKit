import Testing
import FlowCore
import FlowSharedModels
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowTestClock
@testable import FlowOperators

@Suite("debounce operator", .timeLimit(.minutes(1)))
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
            try #require(
                await waitReturns { try await upstream.waitForSubscribers(1) },
                "the debounce never subscribed to the upstream"
            )

            // After each emit, wait until debounce has registered the value
            // before advancing, so the clock never outruns delivery.
            await upstream.emit("h")
            try #require(await waitReturns { try await probe.waitForValue { $0 == "h" } }, "the debounce never took in h")
            await clock.advance(by: .milliseconds(100))
            await upstream.emit("he")
            try #require(await waitReturns { try await probe.waitForValue { $0 == "he" } }, "the debounce never took in he")
            await clock.advance(by: .milliseconds(100))
            await upstream.emit("hel")
            try #require(await waitReturns { try await probe.waitForValue { $0 == "hel" } }, "the debounce never took in hel")

            // Not enough silence yet: debounce is parked on its window timer
            // holding "hel", so it cannot have emitted.
            try #require(await clock.registersSleepers(1), "the sleepers never registered")

            // Advance past the debounce window
            await clock.advance(by: .milliseconds(300))
            try #require(await waitReturns { try await tester.expectValue("hel") }, "hel never came out after the silence")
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

            try #require(
                await waitReturns { try await upstream.waitForSubscribers(1) },
                "the debounce never subscribed to the upstream"
            )

            await upstream.emit(42)
            // Wait until debounce has registered the value and its clock sleep
            // before advancing, instead of racing them with a real sleep.
            try #require(await waitReturns { try await probe.waitForValue { $0 == 42 } }, "the debounce never took in 42")
            try #require(await clock.registersSleepers(1), "the sleepers never registered")
            await clock.advance(by: .seconds(1))
            try #require(await waitReturns { try await tester.expectValue(42) }, "42 never came out after the silence")
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("debounce restarts the window from a value that arrives while the timer sleeps")
    func valueDuringSleepRestartsWindow() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<String>(replay: 0)
        let probe = FlowProbe<String>()
        let received = Recorder<String>()
        let flow = upstream.asFlow().tap(after: probe)
            .debounce(for: .milliseconds(100), clock: clock)
        // All debounce children share one FIFO queue, so the output child is
        // parked in waitForOutput before the upstream first emits. A timer
        // that fires "b" early then hands it straight to that waiter, and "b"
        // is the first value received. On the shared pool the output child
        // could start late: an early "b" then sat in the ready slot, the
        // stale timer at 150ms put "c" over it, and the early fire went
        // unseen. Older runtimes do not retain a task's executor preference,
        // so the test keeps the executor alive.
        let executor = SerialTaskExecutor()
        let task = Task(executorPreference: executor) {
            await flow.collect { received.record($0) }
        }
        defer {
            task.cancel()
            withExtendedLifetime(executor) {}
        }

        try #require(
            await waitReturns { try await upstream.waitForSubscribers(1) },
            "the debounce never subscribed to the upstream"
        )

        // "a" arrives at 0ms. Once its sleep is registered, the clock task
        // is held off waitForDeadline until the clock reaches 100ms.
        await upstream.emit("a")
        try #require(await waitReturns { try await probe.waitForValue { $0 == "a" } }, "the debounce never took in a")
        try #require(await clock.registersSleepers(1), "the timer for the first value never registered")

        // "b" arrives at 50ms while the clock task sleeps, so no clock
        // waiter is parked to take its deadline of 150ms.
        await clock.advance(by: .milliseconds(50))
        await upstream.emit("b")
        try #require(await waitReturns { try await probe.waitForValue { $0 == "b" } }, "the debounce never took in b")

        // Reaching the old deadline must not fire "b". The window restarts,
        // so the timer sleeps again on the deadline of "b". That sleep only
        // starts after clockFired has returned, so "c" below always arrives
        // after the timer has acted on the old deadline.
        await clock.advance(by: .milliseconds(50))
        try #require(
            await clock.registersSleepers(1),
            "the timer fired at the old deadline instead of restarting for the newest value"
        )

        // "c" arrives at 100ms, just after the old deadline of "a". If "b"
        // had wrongly fired at that deadline it would already have gone to
        // the parked output child, ahead of "c".
        await upstream.emit("c")
        try #require(await waitReturns { try await probe.waitForValue { $0 == "c" } }, "the debounce never took in c")
        try #require(await clock.registersSleepers(1), "the timer never registered for the newest value")

        // Step to the stale deadline of "b" (150ms). It must not fire "b"
        // either: "c" replaced it, so the timer sleeps again.
        await clock.advance(by: .milliseconds(50))
        try #require(
            await clock.registersSleepers(1),
            "the timer fired at the deadline of a replaced value"
        )

        // Reach the deadline of "c" (200ms). "c" is the only value that may
        // come out, and it must be the first one received.
        await clock.advance(by: .milliseconds(50))
        try #require(await received.records(atLeast: 1, safetyNet: .seconds(5)), "no value came out at the deadline of c")
        #expect(received.elements.first == "c", "the first value out must be c, not one fired at an older deadline")
    }

    @Test("debounce on empty flow produces empty flow")
    func emptyUpstream() async throws {
        let clock = TestClock()
        let flow = Flow<Int>.empty
        try await flow.debounce(for: .seconds(1), clock: clock).probing { tester in
            try await tester.expectCompletion()
        }
    }

    @Test("debounce flushes the held value immediately when upstream completes")
    func flushesHeldValueOnCompletion() async throws {
        let clock = TestClock()
        let releaseUpstream = Signal()
        let upstream = Flow<Int> { collector in
            await collector.emit(42)
            await releaseUpstream.wait()
        }
        let received = Recorder<Int>()
        let task = Task {
            await upstream.debounce(for: .seconds(60), clock: clock).collect { received.record($0) }
        }
        defer {
            releaseUpstream.fire()
            task.cancel()
        }

        try #require(await clock.registersSleepers(1), "the debounce timer never started")
        // Complete upstream without advancing the 60s clock.
        releaseUpstream.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "debounce hung waiting for the pending timer on completion")
        #expect(received.elements == [42], "the held value must be flushed on normal upstream completion")
        #expect(clock.sleeperCount == 0, "the pending timer must be cancelled on completion")
    }

    @Test("debounce flushes only the latest value on burst completion")
    func flushesOnlyLatestOnBurstCompletion() async throws {
        let clock = TestClock()
        let received = Recorder<Int>()
        let task = Task {
            await Flow(of: 1, 2, 3).debounce(for: .seconds(60), clock: clock).collect { received.record($0) }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "debounce hung on finite burst completion")
        #expect(received.elements == [3], "only the final held value must be flushed")
        #expect(clock.sleeperCount == 0, "no timer may remain after completion")
    }

    @Test("debounce does not flush the held value when cancelled")
    func doesNotFlushHeldValueWhenCancelled() async throws {
        let clock = TestClock()
        let upstream = Flow<Int> { collector in
            await collector.emit(99)
            await parkUntilCancelled()
        }
        let received = Recorder<Int>()
        let task = Task {
            await upstream.debounce(for: .seconds(60), clock: clock).collect { received.record($0) }
        }
        defer { task.cancel() }

        try #require(await clock.registersSleepers(1), "the debounce timer never started")
        task.cancel()
        try #require(await task.returns(safetyNet: .seconds(5)), "cancelled debounce never ended")
        #expect(received.elements.isEmpty, "a cancelled collector must not receive the held value")
        #expect(clock.sleeperCount == 0, "the pending timer must be cancelled")
    }
}
