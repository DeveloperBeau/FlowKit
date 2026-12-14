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
/// The clock task registers its sleep in its own turn, so the first emit can
/// return before the sleep is on the clock. Emitting the same value again
/// only replaces the held value with an equal one. Each emit yields, so this
/// ends as soon as the clock task runs.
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
/// `doneEmitting` once its emit loop has returned, so a test can move the
/// clock with no emit in flight, and fires `cancelled` once its collection
/// is cancelled.
private func oneThenPark(
    _ value: Int,
    clock: TestClock,
    doneEmitting: Signal,
    cancelled: Signal
) -> ThrowingFlow<Int> {
    ThrowingFlow<Int> { collector in
        try await emitUntilTimerPending(value, to: collector, clock: clock)
        doneEmitting.fire()
        await parkUntilCancelled()
        if Task.isCancelled { cancelled.fire() }
    }
}

/// Emits `value` with the timer pending, then parks. Once cancelled it holds
/// until `release` fires and then returns without throwing, so the test
/// decides when the upstream ends relative to the cancelled debounce timer.
///
/// `Signal.wait()` returns at once in a cancelled task, so the hold waits in
/// an unstructured task that does not inherit the cancellation.
private func oneThenParkUntilReleased(_ value: Int, clock: TestClock, release: Signal) -> ThrowingFlow<Int> {
    ThrowingFlow<Int> { collector in
        try await emitUntilTimerPending(value, to: collector, clock: clock)
        await parkUntilCancelled()
        await Task { await release.wait() }.value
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

/// Whether every sleep on `clock` is torn down within a wall-clock safety
/// net, so a timer that never leaves the clock fails by name.
private func clearsSleepers(on clock: TestClock) async -> Bool {
    (try? await withThrowingTimeout(.seconds(5)) {
        try await clock.waitForNoSleepers()
        return true
    }) ?? false
}

/// A `TestClock` that fires `sleepEnded` from inside `sleep`, once the base
/// sleep has returned or thrown, so a test knows the sleeping task is running
/// again and is about to act on the outcome.
private struct SleepEndSignallingClock: Clock {
    typealias Duration = Swift.Duration
    typealias Instant = TestClock.Instant

    let base: TestClock
    let sleepEnded: Signal

    var now: Instant { base.now }
    var minimumResolution: Duration { base.minimumResolution }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        defer { sleepEnded.fire() }
        try await base.sleep(until: deadline, tolerance: tolerance)
    }
}

@Suite("ThrowingFlow rate-limiting operators", .timeLimit(.minutes(1)))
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

            try #require(
                await waitReturns { try await upstream.waitForSubscribers(1) },
                "the debounce never subscribed to the upstream"
            )
            await upstream.emit(42)
            // Wait until debounce has registered the value before advancing.
            try #require(
                await waitReturns { try await probe.waitForValue { $0 == 42 } },
                "the debounce never took in 42"
            )
            try #require(await clock.registersSleepers(1), "the sleepers never registered")
            await clock.advance(by: .seconds(1))
            try #require(await waitReturns { try await tester.expectValue(42) }, "42 never came out after the silence")
        }
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("ThrowingFlow.debounce restarts the window from a value that arrives while the timer sleeps")
    func debounceValueDuringSleepRestartsWindow() async throws {
        let clock = TestClock()
        let upstream = MutableSharedFlow<Int>(replay: 0)
        let probe = FlowProbe<Int>()
        let received = Recorder<Int>()
        let flow = ThrowingFlow<Int> { collector in
            for await value in upstream.asFlow().asAsyncStream() {
                try await collector.emit(value)
            }
        }.tap(after: probe).debounce(for: .milliseconds(100), clock: clock)
        // All debounce children share one FIFO queue, so the output child is
        // parked in waitForOutput before the upstream first emits. A timer
        // that fires 2 early then hands it straight to that waiter, and 2 is
        // the first value received. On the shared pool the output child could
        // start late: an early 2 then sat in the ready slot, the stale timer
        // at 150ms put 3 over it, and the early fire went unseen. Older
        // runtimes do not retain a task's executor preference, so the test
        // keeps the executor alive.
        let executor = SerialTaskExecutor()
        let task = Task(executorPreference: executor) {
            try await flow.collect { received.record($0) }
        }
        defer {
            task.cancel()
            withExtendedLifetime(executor) {}
        }

        try #require(
            await waitReturns { try await upstream.waitForSubscribers(1) },
            "the debounce never subscribed to the upstream"
        )

        // 1 arrives at 0ms. Once its sleep is registered, the clock task
        // is held off waitForDeadline until the clock reaches 100ms.
        await upstream.emit(1)
        try #require(await waitReturns { try await probe.waitForValue { $0 == 1 } }, "the debounce never took in 1")
        try #require(await clock.registersSleepers(1), "the timer for the first value never registered")

        // 2 arrives at 50ms while the clock task sleeps, so no clock
        // waiter is parked to take its deadline of 150ms.
        await clock.advance(by: .milliseconds(50))
        await upstream.emit(2)
        try #require(await waitReturns { try await probe.waitForValue { $0 == 2 } }, "the debounce never took in 2")

        // Reaching the old deadline must not fire 2. The window restarts,
        // so the timer sleeps again on the deadline of 2. That sleep only
        // starts after clockFired has returned, so 3 below always arrives
        // after the timer has acted on the old deadline.
        await clock.advance(by: .milliseconds(50))
        try #require(
            await clock.registersSleepers(1),
            "the timer fired at the old deadline instead of restarting for the newest value"
        )

        // 3 arrives at 100ms, just after the old deadline of 1. If 2 had
        // wrongly fired at that deadline it would already have gone to the
        // parked output child, ahead of 3.
        await upstream.emit(3)
        try #require(await waitReturns { try await probe.waitForValue { $0 == 3 } }, "the debounce never took in 3")
        try #require(await clock.registersSleepers(1), "the timer never registered for the newest value")

        // Step to the stale deadline of 2 (150ms). It must not fire 2
        // either: 3 replaced it, so the timer sleeps again.
        await clock.advance(by: .milliseconds(50))
        try #require(
            await clock.registersSleepers(1),
            "the timer fired at the deadline of a replaced value"
        )

        // Reach the deadline of 3 (200ms). 3 is the only value that may
        // come out, and it must be the first one received.
        await clock.advance(by: .milliseconds(50))
        try #require(await received.records(atLeast: 1, safetyNet: .seconds(5)), "no value came out at the deadline of 3")
        #expect(received.elements.first == 3, "the first value out must be 3, not one fired at an older deadline")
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

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("ThrowingFlow.debounce rethrows an upstream error with the timer pending")
    func debounceUpstreamErrorWithTimerPendingRethrows() async throws {
        let clock = TestClock()
        let emitted = Mutex<[Int]>([])
        // The 60s window is never advanced, so the timer is still pending
        // when the upstream throws.
        let flow = oneThenFail(1, clock: clock).debounce(for: .seconds(60), clock: clock)
        // Run all debounce children on one FIFO queue so the output child is
        // always parked and waiting before the upstream starts emitting and
        // throws. Older runtimes do not retain a task's executor preference,
        // so the test keeps the executor alive.
        let executor = SerialTaskExecutor()
        let task = Task(executorPreference: executor) {
            try await flow.collect { value in emitted.withLock { $0.append(value) } }
        }
        defer {
            task.cancel()
            withExtendedLifetime(executor) {}
        }

        try #require(await task.returns(safetyNet: .seconds(5)), "the upstream error was held by the pending timer")
        await #expect(throws: DebounceBoom()) { try await task.value }
        #expect(clock.sleeperCount == 0, "the pending timer must be cancelled")
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("ThrowingFlow.debounce drops the held value on an upstream error")
    func debounceUpstreamErrorWithTimerPendingEmitsNothing() async throws {
        let clock = TestClock()
        let emitted = Mutex<[Int]>([])
        let flow = oneThenFail(1, clock: clock).debounce(for: .seconds(60), clock: clock)
        // Run all debounce children on one FIFO queue so the output child is
        // always parked and waiting before the upstream starts emitting and
        // throws. Older runtimes do not retain a task's executor preference,
        // so the test keeps the executor alive.
        let executor = SerialTaskExecutor()
        let task = Task(executorPreference: executor) {
            try await flow.collect { value in emitted.withLock { $0.append(value) } }
        }
        defer {
            task.cancel()
            withExtendedLifetime(executor) {}
        }

        try #require(await task.returns(safetyNet: .seconds(5)), "the upstream error was held by the pending timer")
        // Firing the old window now must not reach downstream either.
        await clock.advance(by: .seconds(60))
        #expect(emitted.withLock { $0 }.isEmpty, "the held value must not be flushed after an upstream error")
    }

    @Test("ThrowingFlow.debounce rethrows a downstream error while the upstream stays open")
    func debounceDownstreamErrorWithOpenUpstreamRethrows() async throws {
        let clock = TestClock()
        let doneEmitting = Signal()
        let upstreamCancelled = Signal()
        let task = Task {
            try await oneThenPark(1, clock: clock, doneEmitting: doneEmitting, cancelled: upstreamCancelled)
                .debounce(for: .seconds(1), clock: clock)
                .collect { _ in throw DebounceBoom() }
        }
        defer { task.cancel() }

        // Wait for the emit loop to return, so no late emit of 1 arms a
        // second timer after the clock moves.
        try #require(await doneEmitting.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 1")
        try #require(await registersSleeper(on: clock), "the debounce timer never started")
        await clock.advance(by: .seconds(1))
        try #require(await task.returns(safetyNet: .seconds(5)), "the downstream error was held by the open upstream")
        await #expect(throws: DebounceBoom()) { try await task.value }
    }

    @Test("ThrowingFlow.debounce cancels the open upstream on a downstream error")
    func debounceDownstreamErrorCancelsOpenUpstream() async throws {
        let clock = TestClock()
        let doneEmitting = Signal()
        let upstreamCancelled = Signal()
        let task = Task {
            try await oneThenPark(1, clock: clock, doneEmitting: doneEmitting, cancelled: upstreamCancelled)
                .debounce(for: .seconds(1), clock: clock)
                .collect { _ in throw DebounceBoom() }
        }
        defer { task.cancel() }

        // Wait for the emit loop to return, so no late emit of 1 arms a
        // second timer after the clock moves.
        try #require(await doneEmitting.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 1")
        try #require(await registersSleeper(on: clock), "the debounce timer never started")
        await clock.advance(by: .seconds(1))
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "the open upstream was never cancelled")
        try #require(await task.returns(safetyNet: .seconds(5)), "the collection never ended")
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("ThrowingFlow.debounce emits nothing when the collector is cancelled with the timer pending")
    func debounceCollectorCancelledWithTimerPendingEmitsNothing() async throws {
        let clock = TestClock()
        let sleepEnded = Signal()
        let emitted = Mutex<[Int]>([])
        let release = Signal()
        let flow = oneThenParkUntilReleased(1, clock: clock, release: release)
            .debounce(for: .seconds(1), clock: SleepEndSignallingClock(base: clock, sleepEnded: sleepEnded))
        // All debounce children share one FIFO queue: the output child parks
        // in waitForOutput before the upstream first emits, and no child runs
        // while another is mid-turn. Older runtimes do not retain a task's
        // executor preference, so the test keeps the executor alive.
        let executor = SerialTaskExecutor()
        let task = Task(executorPreference: executor) {
            try await flow.collect { value in emitted.withLock { $0.append(value) } }
        }
        defer {
            release.fire()
            task.cancel()
            withExtendedLifetime(executor) {}
        }

        try #require(await registersSleeper(on: clock), "the debounce timer never started")
        // The cancelled timer must not fire and hand the held value on while
        // the upstream is still open. A timer that does so hands it to the
        // parked output waiter, but only if that happens before the upstream
        // ends: finished() would resume the waiter with nil first and leave
        // the value unread. A sleep leaving the clock does not mean its task
        // has run yet, so the upstream is held until sleepEnded fires from
        // inside the timer task. That task's turn, including any clockFired
        // straight after the sleep, then ends before the released upstream
        // can run on the shared queue.
        task.cancel()
        try #require(await sleepEnded.fires(safetyNet: .seconds(5)), "the cancelled debounce timer never woke from its sleep")
        try #require(await clearsSleepers(on: clock), "the cancelled debounce timer never left the clock")
        await clock.advance(by: .seconds(2))
        release.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "the cancelled collection never ended")
        #expect(emitted.withLock { $0 }.isEmpty, "a cancelled collection must not emit the held value")
    }

    @Test("ThrowingFlow.debounce emits a value whose timer fires while the previous value is still being emitted")
    func debounceTimerFiresWhileEmittingKeepsValue() async throws {
        let clock = TestClock()
        let emitted = Mutex<[Int]>([])
        let receivedOne = Signal()
        let releaseCollector = Signal()
        let emitTwo = Signal()
        let receivedTwo = Signal()
        let doneEmittingOne = Signal()
        let doneEmittingTwo = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await emitUntilTimerPending(1, to: collector, clock: clock)
            doneEmittingOne.fire()
            await emitTwo.wait()
            try await emitUntilTimerPending(2, to: collector, clock: clock)
            doneEmittingTwo.fire()
            await parkUntilCancelled()
        }
        let task = Task {
            try await upstream.debounce(for: .seconds(1), clock: clock).collect { value in
                emitted.withLock { $0.append(value) }
                if value == 1 {
                    // Hold the output child inside downstream.emit, so it is
                    // not parked in waitForOutput when the next timer fires.
                    receivedOne.fire()
                    await releaseCollector.wait()
                } else if value == 2 {
                    receivedTwo.fire()
                }
            }
        }
        defer {
            releaseCollector.fire()
            emitTwo.fire()
            task.cancel()
        }

        // Each advance waits for the emit loop to return first. A re-emit
        // still in flight when the clock moves can arm a second timer for
        // the old value, and the next advance would fire that one instead.
        try #require(await doneEmittingOne.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 1")
        try #require(await registersSleeper(on: clock), "the debounce timer for 1 never started")
        await clock.advance(by: .seconds(1))
        try #require(await receivedOne.fires(safetyNet: .seconds(5)), "1 never reached the collector")

        // The collector is still blocked on 1. Start the timer for 2 and fire
        // it, so clockFired runs with no output waiter parked.
        emitTwo.fire()
        try #require(await doneEmittingTwo.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 2")
        try #require(await registersSleeper(on: clock), "the debounce timer for 2 never started")
        await clock.advance(by: .seconds(1))
        for _ in 0..<10 { await Task.yield() }
        #expect(emitted.withLock { $0 } == [1], "2 must not reach the collector while it is still emitting 1")

        releaseCollector.fire()
        try #require(await receivedTwo.fires(safetyNet: .seconds(5)), "the fired value was dropped while the output child was busy")

        task.cancel()
        try #require(await task.returns(safetyNet: .seconds(5)), "the cancelled collection never ended")
        #expect(emitted.withLock { $0 } == [1, 2], "the collector must receive 1, then 2 exactly once")
    }

    @Test("ThrowingFlow.debounce drops a kept value when the collector is cancelled while emitting")
    func debounceCollectorCancelledWhileEmittingDropsKeptValue() async throws {
        // Proves waitForOutput checks cancellation before it hands on a kept
        // ready value: 2 fires while the collector is still emitting 1, the
        // collection is cancelled, and 2 must never reach the collector.
        let clock = TestClock()
        let emitted = Mutex<[Int]>([])
        let receivedOne = Signal()
        let releaseCollector = Signal()
        let emitTwo = Signal()
        let rearmTwo = Signal()
        let doneEmittingOne = Signal()
        let doneEmittingTwo = Signal()
        let rearmedTwo = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await emitUntilTimerPending(1, to: collector, clock: clock)
            doneEmittingOne.fire()
            await emitTwo.wait()
            try await emitUntilTimerPending(2, to: collector, clock: clock)
            doneEmittingTwo.fire()
            await rearmTwo.wait()
            try await emitUntilTimerPending(2, to: collector, clock: clock)
            rearmedTwo.fire()
            await parkUntilCancelled()
        }
        let task = Task {
            try await upstream.debounce(for: .seconds(1), clock: clock).collect { value in
                emitted.withLock { $0.append(value) }
                if value == 1 {
                    receivedOne.fire()
                    // `Signal.wait()` returns at once in a cancelled task, so
                    // the hold waits in an unstructured task. That keeps the
                    // output child inside downstream.emit until the test
                    // releases it, after the cancellation.
                    await Task { await releaseCollector.wait() }.value
                }
            }
        }
        defer {
            releaseCollector.fire()
            emitTwo.fire()
            rearmTwo.fire()
            task.cancel()
        }

        try #require(await doneEmittingOne.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 1")
        try #require(await registersSleeper(on: clock), "the debounce timer for 1 never started")
        await clock.advance(by: .seconds(1))
        try #require(await receivedOne.fires(safetyNet: .seconds(5)), "1 never reached the collector")

        // The collector is still blocked on 1. Start the timer for 2 and fire
        // it, so clockFired keeps 2 in ready.
        emitTwo.fire()
        try #require(await doneEmittingTwo.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 2")
        try #require(await registersSleeper(on: clock), "the debounce timer for 2 never started")
        await clock.advance(by: .seconds(1))

        // The clock task only sleeps again after clockFired has returned, so
        // a new timer proves 2 already sits in ready before the cancel.
        rearmTwo.fire()
        try #require(await rearmedTwo.fires(safetyNet: .seconds(5)), "the upstream never finished emitting 2 again")
        try #require(await registersSleeper(on: clock), "the clock task never ran clockFired for 2")

        task.cancel()
        releaseCollector.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "the cancelled collection never ended")
        #expect(emitted.withLock { $0 } == [1], "a cancelled collection must not emit the kept value")
    }

    @Test("ThrowingFlow.debounce flushes the held value immediately when upstream completes")
    func debounceFlushesHeldValueOnCompletion() async throws {
        let clock = TestClock()
        let releaseUpstream = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(42)
            await releaseUpstream.wait()
        }
        let received = Recorder<Int>()
        let task = Task {
            try await upstream.debounce(for: .seconds(60), clock: clock).collect { received.record($0) }
        }
        defer {
            releaseUpstream.fire()
            task.cancel()
        }

        try #require(await clock.registersSleepers(1), "the debounce timer never started")
        releaseUpstream.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "debounce hung waiting for the pending timer on completion")
        try await task.value
        #expect(received.elements == [42], "the held value must be flushed on normal upstream completion")
        #expect(clock.sleeperCount == 0, "the pending timer must be cancelled on completion")
    }

    @Test("ThrowingFlow.debounce flushes only the latest value on burst completion")
    func debounceFlushesOnlyLatestOnBurstCompletion() async throws {
        let clock = TestClock()
        let received = Recorder<Int>()
        let task = Task {
            try await ThrowingFlow(of: 1, 2, 3).debounce(for: .seconds(60), clock: clock).collect { received.record($0) }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "debounce hung on finite burst completion")
        try await task.value
        #expect(received.elements == [3], "only the final held value must be flushed")
        #expect(clock.sleeperCount == 0, "no timer may remain after completion")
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

    @Test("ThrowingFlow.throttle rethrows a downstream error while the upstream stays open")
    func throttleDownstreamErrorWithOpenUpstreamRethrows() async throws {
        let clock = TestClock()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
        }
        let task = Task {
            try await upstream.throttle(for: .seconds(60), clock: clock).collect { _ in
                throw DebounceBoom()
            }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "the downstream error was held by the open upstream")
        await #expect(throws: DebounceBoom()) { try await task.value }
        try #require(await clearsSleepers(on: clock), "the throttle window timer was never cancelled")
    }

    @Test("ThrowingFlow.throttle cancels the open upstream on a downstream error")
    func throttleDownstreamErrorCancelsOpenUpstream() async throws {
        let clock = TestClock()
        let upstreamCancelled = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }
        let task = Task {
            try await upstream.throttle(for: .seconds(60), clock: clock).collect { _ in
                throw DebounceBoom()
            }
        }
        defer { task.cancel() }

        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "the open upstream was never cancelled")
        try #require(await task.returns(safetyNet: .seconds(5)), "the collection never ended")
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

            try #require(
                await waitReturns { try await upstream.waitForSubscribers(1) },
                "the sample never subscribed to the upstream"
            )
            await upstream.emit(1)
            await upstream.emit(2)
            // Wait until sample has stored the burst before advancing.
            try #require(
                await waitReturns { try await probe.waitForValue { $0 == 2 } },
                "the sample never stored the burst"
            )
            try #require(await clock.registersSleepers(1), "the sleepers never registered")
            await clock.advance(by: .seconds(1))
            try #require(await waitReturns { try await tester.expectValue(2) }, "the sample never emitted at the interval")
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

    @Test("ThrowingFlow.sample rethrows a downstream error while the upstream stays open")
    func sampleDownstreamErrorWithOpenUpstreamRethrows() async throws {
        let clock = TestClock()
        let stored = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            stored.fire()
            await parkUntilCancelled()
        }
        let task = Task {
            try await upstream.sample(every: .seconds(1), clock: clock).collect { _ in
                throw DebounceBoom()
            }
        }
        defer { task.cancel() }

        try #require(await stored.fires(safetyNet: .seconds(5)), "the upstream never stored the value")
        try #require(await registersSleeper(on: clock), "the sample timer never started")
        await clock.advance(by: .seconds(1))
        try #require(await task.returns(safetyNet: .seconds(5)), "the downstream error was held by the open upstream")
        await #expect(throws: DebounceBoom()) { try await task.value }
    }

    @Test("ThrowingFlow.sample cancels the open upstream on a downstream error")
    func sampleDownstreamErrorCancelsOpenUpstream() async throws {
        let clock = TestClock()
        let stored = Signal()
        let upstreamCancelled = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            stored.fire()
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }
        let task = Task {
            try await upstream.sample(every: .seconds(1), clock: clock).collect { _ in
                throw DebounceBoom()
            }
        }
        defer { task.cancel() }

        try #require(await stored.fires(safetyNet: .seconds(5)), "the upstream never stored the value")
        try #require(await registersSleeper(on: clock), "the sample timer never started")
        await clock.advance(by: .seconds(1))
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "the open upstream was never cancelled")
        try #require(await task.returns(safetyNet: .seconds(5)), "the collection never ended")
    }
}
