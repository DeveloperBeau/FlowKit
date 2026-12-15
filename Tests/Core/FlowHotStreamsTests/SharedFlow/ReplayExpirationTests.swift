import Testing
import FlowTestSupport
import Foundation
import FlowCore
import FlowSharedModels
import FlowTestClock
import FlowTestingCore
@testable import FlowHotStreams

/// Yields a bounded number of times so a "did not happen" assertion gives the
/// wrong behaviour every scheduling chance to occur before it is checked.
private func settle() async {
    for _ in 0..<100 { await Task.yield() }
}

/// Builds a coordinator whose start, stop and replay reset fire signals, so a
/// test can assert on each independently.
private func makeCoordinator(
    stopTimeout: Duration,
    replayExpiration: Duration,
    clock: TestClock,
    stopped: Signal,
    resets: Recorder<Void>
) -> SharingCoordinator {
    SharingCoordinator(
        strategy: .whileSubscribed(stopTimeout: stopTimeout, replayExpiration: replayExpiration),
        clock: clock,
        start: {},
        stop: { stopped.fire() },
        resetReplay: { resets.record(()) }
    )
}

@Suite("SharingCoordinator replay expiration")
struct ReplayExpirationCoordinatorTests {
    @Test("replay is reset once replayExpiration elapses after the last subscriber leaves")
    func resetsAfterExpiration() async throws {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .zero, replayExpiration: .seconds(3),
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidDisappear()
        try #require(await clock.registersSleepers(1), "the expiration sleep never registered")

        await clock.advance(by: .seconds(2))
        await settle()
        #expect(resets.count == 0, "the replay must survive until replayExpiration elapses")

        await clock.advance(by: .seconds(1))
        try #require(await resets.records(atLeast: 1, safetyNet: .seconds(5)), "replay was never reset after expiration")
        #expect(resets.count == 1)
        await coordinator.deactivate()
    }

    @Test("a subscriber returning before replayExpiration keeps the replay")
    func returningSubscriberKeepsReplay() async throws {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .zero, replayExpiration: .seconds(3),
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidDisappear()
        try #require(await clock.registersSleepers(1), "the expiration sleep never registered")

        await clock.advance(by: .seconds(2))
        await coordinator.subscriberDidAppear() // cancels the pending reset
        try #require(await clock.registersNoSleepers(), "the cancelled reset's sleep teardown")
        await clock.advance(by: .seconds(10))
        await settle()
        #expect(resets.count == 0, "a returning subscriber must cancel the reset")
        await coordinator.deactivate()
    }

    @Test("zero replayExpiration resets the replay before subscriberDidDisappear returns")
    func zeroExpirationResetsAtOnce() async {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .zero, replayExpiration: .zero,
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        #expect(resets.count == 0, "nothing resets while a subscriber is attached")
        await coordinator.subscriberDidDisappear()
        #expect(resets.count == 1)
        #expect(clock.sleeperCount == 0, "a zero expiration must never register a sleeper")
        await coordinator.deactivate()
    }

    @Test("a remaining subscriber prevents the replay reset")
    func remainingSubscriberPreventsReset() async {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .zero, replayExpiration: .zero,
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidDisappear()
        #expect(resets.count == 0, "the replay must survive while a subscriber is attached")
        await coordinator.deactivate()
    }

    @Test("replayExpiration shorter than stopTimeout resets the replay before the upstream stops")
    func expirationShorterThanStopTimeout() async throws {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .seconds(5), replayExpiration: .seconds(2),
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidDisappear()
        try #require(await clock.registersSleepers(2), "the two expiration sleeps")

        await clock.advance(by: .seconds(2))
        try #require(await resets.records(atLeast: 1, safetyNet: .seconds(5)), "replay was never reset after expiration")
        await settle()
        #expect(resets.count == 1, "the replay expires 2 s after the last subscriber left")
        #expect(!stopped.hasFired, "the upstream keeps running until stopTimeout")

        await clock.advance(by: .seconds(3))
        try #require(await stopped.fires(safetyNet: .seconds(5)), "upstream never stopped after stopTimeout")
        #expect(resets.count == 1, "the stop must not reset the replay a second time")
        await coordinator.deactivate()
    }

    @Test("replayExpiration longer than stopTimeout resets the replay after the upstream stops")
    func expirationLongerThanStopTimeout() async throws {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .seconds(2), replayExpiration: .seconds(5),
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidDisappear()
        try #require(await clock.registersSleepers(2), "the two expiration sleeps")

        await clock.advance(by: .seconds(2))
        try #require(await stopped.fires(safetyNet: .seconds(5)), "upstream never stopped after stopTimeout")
        await settle()
        #expect(resets.count == 0, "the replay outlives the upstream until replayExpiration")

        // Counted from the last unsubscribe, not from the stop: 3 s more, not 5.
        await clock.advance(by: .seconds(3))
        try #require(await resets.records(atLeast: 1, safetyNet: .seconds(5)), "replay was never reset after expiration")
        #expect(resets.count == 1)
        await coordinator.deactivate()
    }

    @Test("each resubscribe cycle restarts the expiration and resets once per expiry")
    func multipleCycles() async throws {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .zero, replayExpiration: .seconds(3),
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()

        for cycle in 1...3 {
            await coordinator.subscriberDidAppear()
            await coordinator.subscriberDidDisappear()
            try #require(await clock.registersSleepers(1), "cycle \(cycle) expiration sleep")
            await clock.advance(by: .seconds(2))
            await coordinator.subscriberDidAppear() // a quick return keeps the replay
            try #require(await clock.registersNoSleepers(), "cycle \(cycle) sleep teardown after the quick return")
            await coordinator.subscriberDidDisappear()
            try #require(await clock.registersSleepers(1), "cycle \(cycle) fresh expiration sleep")
            // The fresh expiration counts from this leave, so 2 s is not enough.
            await clock.advance(by: .seconds(2))
            await settle()
            #expect(resets.count == cycle - 1, "cycle \(cycle) reset before its fresh expiration")
            await clock.advance(by: .seconds(1))
            try #require(
                await resets.records(atLeast: cycle, safetyNet: .seconds(5)),
                "cycle \(cycle) replay reset never ran"
            )
            #expect(resets.count == cycle, "cycle \(cycle) did not reset after its expiration")
        }
        await coordinator.deactivate()
    }

    @Test("deactivate while the expiration is pending cancels the reset")
    func deactivateCancelsPendingReset() async throws {
        let clock = TestClock()
        let stopped = Signal()
        let resets = Recorder<Void>()
        let coordinator = makeCoordinator(
            stopTimeout: .zero, replayExpiration: .seconds(3),
            clock: clock, stopped: stopped, resets: resets
        )
        await coordinator.activate()
        await coordinator.subscriberDidAppear()
        await coordinator.subscriberDidDisappear()
        try #require(await clock.registersSleepers(1), "the pending expiration sleep")

        await coordinator.deactivate()
        try #require(await clock.registersNoSleepers(), "the sleep teardown after deactivate")
        await clock.advance(by: .seconds(10))
        await settle()
        #expect(resets.count == 0, "a deactivated coordinator must not reset the replay")
    }

    @Test("eager and lazy strategies never reset the replay")
    func eagerAndLazyNeverReset() async {
        for strategy in [SharingStrategy.eager, .lazy] {
            let resets = Recorder<Void>()
            let coordinator = SharingCoordinator(
                strategy: strategy, clock: TestClock(),
                start: {}, stop: {}, resetReplay: { resets.record(()) }
            )
            await coordinator.activate()
            await coordinator.subscriberDidAppear()
            await coordinator.subscriberDidDisappear()
            await settle()
            #expect(resets.count == 0, "\(strategy) must keep the replay")
            await coordinator.deactivate()
        }
    }
}

/// A cold source that emits its start number (1 on the first start, 2 on the
/// second, ...) and then idles until cancelled. A subscriber whose first value
/// is a lower number than the current start received a stale replay.
private final class NumberedUpstream: Sendable {
    private let starts = Mutex(0)
    let emitted = Recorder<Int>()

    func flow() -> Flow<Int> {
        Flow<Int> { [starts, emitted] collector in
            let number = starts.withLock { count -> Int in
                count += 1
                return count
            }
            await collector.emit(number)
            emitted.record(number)
            await parkUntilCancelled()
        }
    }
}

/// Collects the first value of `flow` and returns it.
private func firstValue(of flow: Flow<Int>) async throws -> Int? {
    let first = Mutex<Int?>(nil)
    let received = Signal()
    let task = Task {
        await flow.collect { value in
            first.withLock { if $0 == nil { $0 = value } }
            received.fire()
        }
    }
    defer { task.cancel() }
    try #require(await received.fires(safetyNet: .seconds(5)), "firstValue never received an element")
    task.cancel()
    await task.value
    return first.withLock { $0 }
}

@Suite("asSharedFlow replay expiration")
struct ReplayExpirationSharedFlowTests {
    @Test("zero replayExpiration: a subscriber arriving right after the last one left sees no stale value")
    func zeroExpirationNoStaleValue() async throws {
        let upstream = NumberedUpstream()
        let shared = upstream.flow().asSharedFlow(
            replay: 1, strategy: .whileSubscribed(stopTimeout: .zero, replayExpiration: .zero),
            clock: TestClock()
        )
        #expect(try await firstValue(of: shared.asFlow()) == 1)
        // Back to back with the first subscriber's exit.
        #expect(try await firstValue(of: shared.asFlow()) == 2, "the second subscriber received the stale replay")
        #expect(try await firstValue(of: shared.asFlow()) == 3, "the third subscriber received the stale replay")
    }

    @Test("zero replayExpiration with a running upstream: a returning subscriber sees no stale value")
    func zeroExpirationWithStopTimeoutNoStaleValue() async throws {
        let clock = TestClock()
        let upstream = NumberedUpstream()
        let shared = upstream.flow().asSharedFlow(
            replay: 1, strategy: .whileSubscribed(stopTimeout: .seconds(5), replayExpiration: .zero),
            clock: clock
        )
        let first = Task { await shared.asFlow().collect { _ in } }
        try #require(
            await upstream.emitted.records(atLeast: 1, safetyNet: .seconds(5)),
            "upstream never emitted initial value"
        )
        first.cancel()
        await first.value
        try #require(await clock.registersSleepers(1), "the expiration sleep after the first subscriber left")

        // The upstream is still running, so nothing re-emits: the replay must be empty.
        let leftover = Recorder<Int>()
        let second = Task { await shared.asFlow().collect { leftover.record($0) } }
        try await (shared as? any SubscriberCountWaiting)?.waitForSubscribers(1)
        await settle()
        #expect(leftover.elements.isEmpty, "the returning subscriber received the stale replay")
        second.cancel()
        await second.value
    }

    @Test("non-zero replayExpiration keeps the replay for a subscriber returning in time")
    func replayKeptWithinExpiration() async throws {
        let clock = TestClock()
        let upstream = NumberedUpstream()
        let shared = upstream.flow().asSharedFlow(
            replay: 1, strategy: .whileSubscribed(stopTimeout: .zero, replayExpiration: .seconds(5)),
            clock: clock
        )
        #expect(try await firstValue(of: shared.asFlow()) == 1)
        try #require(await clock.registersSleepers(1), "the replay expiration sleep")
        await clock.advance(by: .seconds(4))
        #expect(try await firstValue(of: shared.asFlow()) == 1, "the replay must survive inside the expiration")
    }

    @Test("a returning subscriber gets the replay before the restarted upstream's first value")
    func returningSubscriberGetsReplayBeforeRestart() async throws {
        let clock = TestClock()
        let upstream = NumberedUpstream()
        let shared = upstream.flow().asSharedFlow(
            replay: 1, strategy: .whileSubscribed(stopTimeout: .zero, replayExpiration: .seconds(5)),
            clock: clock
        )

        // Contention inside the test: one spinner per core keeps the scheduler
        // busy, which widens the window between a subscriber attaching and the
        // restarted upstream's first emit.
        let stopSpinning = Signal()
        let spinners = (0..<ProcessInfo.processInfo.activeProcessorCount).map { _ in
            Task<Void, Never> {
                while !stopSpinning.hasFired { await Task.yield() }
            }
        }

        var failure: (any Error)?
        do {
            for cycle in 1...200 {
                try await returnWithinExpiration(cycle: cycle, to: shared, of: upstream, on: clock)
            }
        } catch {
            failure = error
        }

        stopSpinning.fire()
        for (index, spinner) in spinners.enumerated() {
            #expect(await spinner.returns(), "spinner \(index) never stopped")
        }
        if let failure { throw failure }
    }

    /// One cycle of the returning-subscriber test: a fresh subscriber reads its
    /// first value, leaves once the upstream's `cycle`th start has emitted, and
    /// the clock moves to 1 s short of the replay expiration.
    private func returnWithinExpiration(
        cycle: Int,
        to shared: any SharedFlow<Int>,
        of upstream: NumberedUpstream,
        on clock: TestClock
    ) async throws {
        let values = Recorder<Int>()
        let subscriber = Task { await shared.asFlow().collect { values.record($0) } }
        defer { subscriber.cancel() }

        // Cycle 1 has no replay, so the first start's 1 arrives. Every later
        // cycle must read the previous start's number from the kept replay.
        try #require(await values.records(atLeast: 1), "cycle \(cycle) first value")
        let expected = cycle == 1 ? 1 : cycle - 1
        try #require(
            values.elements.first == expected,
            "cycle \(cycle): the restarted upstream's value replaced the replay before the subscriber read it"
        )

        try #require(await upstream.emitted.records(atLeast: cycle), "cycle \(cycle) upstream start \(cycle) emit")
        subscriber.cancel()
        try #require(await subscriber.returns(), "cycle \(cycle) subscriber exit")
        try #require(await clock.registersSleepers(1), "cycle \(cycle) expiration sleep")
        await clock.advance(by: .seconds(4))
    }

    @Test("non-zero replayExpiration clears the replay once it elapses")
    func replayClearedAfterExpiration() async throws {
        let clock = TestClock()
        let upstream = NumberedUpstream()
        let shared = upstream.flow().asSharedFlow(
            replay: 1, strategy: .whileSubscribed(stopTimeout: .zero, replayExpiration: .seconds(5)),
            clock: clock
        )
        #expect(try await firstValue(of: shared.asFlow()) == 1)
        try #require(await clock.registersSleepers(1), "the replay expiration sleep")
        await clock.advance(by: .seconds(5))
        try #require(await clock.registersNoSleepers(), "the sleep teardown after the expiration elapsed")
        await settle()
        #expect(try await firstValue(of: shared.asFlow()) == 2, "the expired replay was delivered")
    }

    @Test("asStateFlow keeps its value after replayExpiration: a state flow always has a value")
    func stateFlowKeepsValue() async throws {
        let clock = TestClock()
        let upstream = NumberedUpstream()
        let state = upstream.flow().asStateFlow(
            initialValue: 0,
            strategy: .whileSubscribed(stopTimeout: .zero, replayExpiration: .zero),
            clock: clock
        )
        let subscriber = Task { await state.asFlow().collect { _ in } }
        try #require(
            await upstream.emitted.records(atLeast: 1, safetyNet: .seconds(5)),
            "upstream never emitted initial value"
        )
        subscriber.cancel()
        await subscriber.value
        await settle()
        #expect(state.value == 1, "replayExpiration must not reset a StateFlow's value")
    }
}

/// A cold source whose first run, once cancelled, still has one emit in
/// flight. The test holds that emit behind `gate`, so it can land after the
/// coordinator has stopped the run. Later runs emit their start number and idle.
private final class LateEmitUpstream: Sendable {
    private let starts = Mutex(0)
    let firstEmitted = Signal()
    let gate = Signal()
    let lateEmitDone = Signal()

    func flow() -> Flow<Int> {
        Flow<Int> { [starts, firstEmitted, gate, lateEmitDone] collector in
            let number = starts.withLock { count -> Int in
                count += 1
                return count
            }
            await collector.emit(number)
            guard number == 1 else {
                await parkUntilCancelled()
                return
            }
            firstEmitted.fire()
            await parkUntilCancelled()
            await gate.wait()
            await collector.emit(99)
            lateEmitDone.fire()
        }
    }
}

@Suite("asSharedFlow emit after stop")
struct EmitAfterStopTests {
    @Test("zero replayExpiration: an emit in flight when the upstream stops cannot refill the replay")
    func lateEmitDoesNotSurviveReset() async throws {
        let upstream = LateEmitUpstream()
        let shared = upstream.flow().asSharedFlow(
            replay: 1, strategy: .whileSubscribed(stopTimeout: .zero, replayExpiration: .zero),
            clock: TestClock()
        )
        let first = Task { await shared.asFlow().collect { _ in } }
        try #require(await upstream.firstEmitted.fires(safetyNet: .seconds(5)), "upstream never emitted first value")
        first.cancel()
        // Without the fix the last subscriber leaves at once. With it the
        // departure waits for the stopped upstream, so the timeout lets the
        // gate open either way. The gate opens after the reset has run or is
        // waiting for the upstream, which is the order that exposes the race.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await first.value }
            group.addTask { try? await Task.sleep(for: .milliseconds(300)) }
            await group.next()
            group.cancelAll()
        }
        upstream.gate.fire()
        try #require(await upstream.lateEmitDone.fires(safetyNet: .seconds(5)), "upstream late emit never completed")
        await first.value
        #expect(try await firstValue(of: shared.asFlow()) == 2, "the late emit left a stale value in the replay")
    }
}
