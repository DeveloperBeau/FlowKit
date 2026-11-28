import Testing
import FlowCore
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowTestClock
@testable import FlowOperators

private struct DebounceBoom: Error, Equatable {}

/// Emits `value` until the debounce timer is sleeping on `clock`.
///
/// debounce drops the deadline of a value that arrives before its clock task
/// is parked waiting for one, so a single emit can leave no timer at all.
/// Emitting the same value again replaces the held value and starts the timer
/// once the clock task is parked. Each emit yields, so this ends as soon as
/// the clock task runs.
private func emitUntilTimerPending(
    _ value: Int,
    to collector: ThrowingCollector<Int>,
    clock: TestClock
) async throws {
    try await collector.emit(value)
    while clock.sleeperCount == 0 && !Task.isCancelled {
        try await collector.emit(value)
    }
}

/// Emits `value` with the timer pending, then fails.
private func oneThenFail(_ value: Int, clock: TestClock) -> ThrowingFlow<Int> {
    ThrowingFlow<Int> { collector in
        try await emitUntilTimerPending(value, to: collector, clock: clock)
        throw DebounceBoom()
    }
}

/// Emits `value` with the timer pending, then never completes. Fires
/// `cancelled` once its collection is cancelled.
private func oneThenPark(_ value: Int, clock: TestClock, cancelled: Signal) -> ThrowingFlow<Int> {
    ThrowingFlow<Int> { collector in
        try await emitUntilTimerPending(value, to: collector, clock: clock)
        await parkUntilCancelled()
        if Task.isCancelled { cancelled.fire() }
    }
}

/// Collects `flow` in its own task, recording every value, so the test can
/// bound the join with `returns(safetyNet:)` instead of awaiting it.
private func collectInTask(
    _ flow: ThrowingFlow<Int>,
    recording values: Mutex<[Int]>
) -> Task<Void, any Error> {
    Task {
        try await flow.collect { value in values.withLock { $0.append(value) } }
    }
}

/// Whether the debounce timer registers its sleep on `clock` within a
/// wall-clock safety net, so a missing sleep fails by name.
private func registersSleeper(on clock: TestClock) async -> Bool {
    (try? await withThrowingTimeout(.seconds(5)) {
        try await clock.waitForSleepers(1)
        return true
    }) ?? false
}

@Suite("ThrowingFlow rate-limiting operators")
struct ThrowingFlowRateLimitingTests {
    // MARK: - debounce

    @Test("ThrowingFlow.debounce emits after silence")
    func debounceEmitsAfterSilence() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<Int>(replay: 0)
        let probe = FlowProbe<Int>()

        try await ProbeScope.run { scope in
            let tester = scope.probe(
                ThrowingFlow<Int> { collector in
                    for await value in upstream.asFlow().asAsyncStream() {
                        try await collector.emit(value)
                    }
                }.tap(after: probe).debounce(for: .seconds(1), clock: clock)
            )

            try await upstream.waitForSubscribers(1)
            await upstream.emit(42)
            // Wait until debounce has registered the value before advancing.
            try await probe.waitForValue { $0 == 42 }
            try #require(await clock.registersSleepers(1), "the sleepers never registered")
            await clock.advance(by: .seconds(1))
            try await tester.expectValue(42)
        }
    }

    @Test("ThrowingFlow.debounce propagates errors")
    func debouncePropagatesError() async throws {
        struct DebounceError: Error, Equatable {}
        let flow = ThrowingFlow<Int> { _ in throw DebounceError() }
        let clock = TestClock()
        try await flow.debounce(for: .seconds(1), clock: clock).probing { tester in
            try await tester.expectError(DebounceError())
        }
    }

    @Test("ThrowingFlow.debounce rethrows an upstream error with the timer pending")
    func debounceUpstreamErrorWithTimerPendingRethrows() async throws {
        let clock = TestClock()
        let emitted = Mutex<[Int]>([])
        // The 60s window is never advanced, so the timer is still pending
        // when the upstream throws.
        let task = collectInTask(
            oneThenFail(1, clock: clock).debounce(for: .seconds(60), clock: clock),
            recording: emitted
        )
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "the upstream error was held by the pending timer")
        await #expect(throws: DebounceBoom()) { try await task.value }
        #expect(clock.sleeperCount == 0, "the pending timer must be cancelled")
    }

    @Test("ThrowingFlow.debounce drops the held value on an upstream error")
    func debounceUpstreamErrorWithTimerPendingEmitsNothing() async throws {
        let clock = TestClock()
        let emitted = Mutex<[Int]>([])
        let task = collectInTask(
            oneThenFail(1, clock: clock).debounce(for: .seconds(60), clock: clock),
            recording: emitted
        )
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "the upstream error was held by the pending timer")
        // Firing the old window now must not reach downstream either.
        await clock.advance(by: .seconds(60))
        #expect(emitted.withLock { $0 }.isEmpty, "the held value must not be flushed after an upstream error")
    }

    @Test("ThrowingFlow.debounce rethrows a downstream error while the upstream stays open")
    func debounceDownstreamErrorWithOpenUpstreamRethrows() async throws {
        let clock = TestClock()
        let upstreamCancelled = Signal()
        let task = Task {
            try await oneThenPark(1, clock: clock, cancelled: upstreamCancelled)
                .debounce(for: .seconds(1), clock: clock)
                .collect { _ in throw DebounceBoom() }
        }
        defer { task.cancel() }

        try #require(await registersSleeper(on: clock), "the debounce timer never started")
        await clock.advance(by: .seconds(1))
        try #require(await task.returns(safetyNet: .seconds(5)), "the downstream error was held by the open upstream")
        await #expect(throws: DebounceBoom()) { try await task.value }
    }

    @Test("ThrowingFlow.debounce cancels the open upstream on a downstream error")
    func debounceDownstreamErrorCancelsOpenUpstream() async throws {
        let clock = TestClock()
        let upstreamCancelled = Signal()
        let task = Task {
            try await oneThenPark(1, clock: clock, cancelled: upstreamCancelled)
                .debounce(for: .seconds(1), clock: clock)
                .collect { _ in throw DebounceBoom() }
        }
        defer { task.cancel() }

        try #require(await registersSleeper(on: clock), "the debounce timer never started")
        await clock.advance(by: .seconds(1))
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "the open upstream was never cancelled")
        try #require(await task.returns(safetyNet: .seconds(5)), "the collection never ended")
    }

    // MARK: - throttle

    @Test("ThrowingFlow.throttle emits first value immediately")
    func throttleFirstValue() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<Int>(replay: 0)

        try await ProbeScope.run { scope in
            let tester = scope.probe(
                ThrowingFlow<Int> { collector in
                    for await value in upstream.asFlow().asAsyncStream() {
                        try await collector.emit(value)
                    }
                }.throttle(for: .seconds(1), clock: clock)
            )

            try await upstream.waitForSubscribers(1)
            await upstream.emit(1)
            try await tester.expectValue(1)
        }
    }

    @Test("ThrowingFlow.throttle propagates errors")
    func throttlePropagatesError() async throws {
        struct ThrottleError: Error, Equatable {}
        let flow = ThrowingFlow<Int> { _ in throw ThrottleError() }
        let clock = TestClock()
        try await flow.throttle(for: .seconds(1), clock: clock).probing { tester in
            try await tester.expectError(ThrottleError())
        }
    }

    // MARK: - removeDuplicates

    @Test("ThrowingFlow.removeDuplicates drops consecutive equals")
    func removeDuplicatesDrops() async throws {
        let flow = ThrowingFlow(of: 1, 1, 2, 2, 3)
        try await flow.removeDuplicates().probing { tester in
            try await tester.expectValue(1)
            try await tester.expectValue(2)
            try await tester.expectValue(3)
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.removeDuplicates with predicate")
    func removeDuplicatesByPredicate() async throws {
        let flow = ThrowingFlow(of: "Hello", "HELLO", "World")
        try await flow.removeDuplicates(by: { $0.lowercased() == $1.lowercased() }).probing { tester in
            try await tester.expectValue("Hello")
            try await tester.expectValue("World")
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.removeDuplicates propagates errors")
    func removeDuplicatesPropagatesError() async throws {
        struct DedupError: Error, Equatable {}
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw DedupError()
        }
        try await flow.removeDuplicates().probing { tester in
            try await tester.expectValue(1)
            try await tester.expectError(DedupError())
        }
    }

    // MARK: - sample

    @Test("ThrowingFlow.sample emits at intervals")
    func sampleEmitsAtIntervals() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<Int>(replay: 0)
        let probe = FlowProbe<Int>()

        try await ProbeScope.run { scope in
            let tester = scope.probe(
                ThrowingFlow<Int> { collector in
                    for await value in upstream.asFlow().asAsyncStream() {
                        try await collector.emit(value)
                    }
                }.tap(after: probe).sample(every: .seconds(1), clock: clock)
            )

            try await upstream.waitForSubscribers(1)
            await upstream.emit(1)
            await upstream.emit(2)
            // Wait until sample has stored the burst before advancing.
            try await probe.waitForValue { $0 == 2 }
            try #require(await clock.registersSleepers(1), "the sleepers never registered")
            await clock.advance(by: .seconds(1))
            try await tester.expectValue(2)
        }
    }

    @Test("ThrowingFlow.sample propagates errors")
    func samplePropagatesError() async throws {
        struct SampleError: Error, Equatable {}
        let flow = ThrowingFlow<Int> { _ in throw SampleError() }
        let clock = TestClock()
        try await flow.sample(every: .seconds(1), clock: clock).probing { tester in
            try await tester.expectError(SampleError())
        }
    }
}
