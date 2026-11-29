import Testing
import FlowCore
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowTestClock
@testable import FlowOperators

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

@Suite("ThrowingFlow.throttle errors", .timeLimit(.minutes(1)))
struct ThrowingFlowThrottleErrorTests {
    private struct Boom: Error, Equatable {}

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("a downstream error cancels the open upstream and the pending timer")
    func downstreamErrorCancelsOpenUpstreamAndPendingTimer() async throws {
        let clock = TestClock()
        let recorded = Recorder<Int>()
        let secondEmitted = Signal()
        let upstreamCancelled = Signal()
        let executor = SerialTaskExecutor()

        let flow = ThrowingFlow<Int> { downstream in
            defer { upstreamCancelled.fire() }
            try await downstream.emit(1)
            try await downstream.emit(2)
            secondEmitted.fire()
            await parkUntilCancelled()
        }.throttle(for: .seconds(60), clock: clock)

        let task = Task(executorPreference: executor) {
            defer { withExtendedLifetime(executor) {} }
            try await flow.collect { value in
                recorded.record(value)
                guard value == 1 else { return }
                #expect(await secondEmitted.fires(safetyNet: .seconds(5)), "the second value was never emitted")
                #expect(await clock.registersSleepers(1), "the window timer never registered")
                throw Boom()
            }
        }

        #expect(await task.returns(safetyNet: .seconds(5)), "collect did not return after the downstream error")
        await #expect(throws: Boom.self) { try await task.value }
        #expect(await upstreamCancelled.fires(safetyNet: .seconds(5)), "the open upstream was never cancelled")
        #expect(clock.sleeperCount == 0, "the window timer is still pending")
        #expect(recorded.elements == [1])

        await clock.advance(by: .seconds(120))
        #expect(recorded.elements == [1], "a value was emitted after the error")
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("an upstream error cancels the open downstream and the pending timer")
    func upstreamErrorCancelsOpenDownstreamAndPendingTimer() async throws {
        let clock = TestClock()
        let recorded = Recorder<Int>()
        let downstreamEntered = Signal()
        let downstreamCancelled = Signal()
        let executor = SerialTaskExecutor()

        let flow = ThrowingFlow<Int> { downstream in
            try await downstream.emit(1)
            #expect(await downstreamEntered.fires(safetyNet: .seconds(5)), "the downstream never received the first value")
            try await downstream.emit(2)
            #expect(await clock.registersSleepers(1), "the window timer never registered")
            throw Boom()
        }.throttle(for: .seconds(60), clock: clock)

        let task = Task(executorPreference: executor) {
            defer { withExtendedLifetime(executor) {} }
            try await flow.collect { value in
                recorded.record(value)
                downstreamEntered.fire()
                defer { downstreamCancelled.fire() }
                await parkUntilCancelled()
            }
        }

        #expect(await task.returns(safetyNet: .seconds(5)), "collect did not return after the upstream error")
        await #expect(throws: Boom.self) { try await task.value }
        #expect(await downstreamCancelled.fires(safetyNet: .seconds(5)), "the open downstream was never cancelled")
        #expect(clock.sleeperCount == 0, "the window timer is still pending")
        #expect(recorded.elements == [1])

        await clock.advance(by: .seconds(120))
        #expect(recorded.elements == [1], "a value was emitted after the error")
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("an upstream error drops the held value and cancels the timer", arguments: [true, false])
    func upstreamErrorDropsHeldValueAndCancelsTimer(latest: Bool) async throws {
        let clock = TestClock()
        let recorded = Recorder<Int>()
        let firstReceived = Signal()
        let executor = SerialTaskExecutor()

        let flow = ThrowingFlow<Int> { downstream in
            try await downstream.emit(1)
            #expect(await firstReceived.fires(safetyNet: .seconds(5)), "the downstream never received the first value")
            try await downstream.emit(2)
            try await downstream.emit(3)
            #expect(await clock.registersSleepers(1), "the window timer never registered")
            throw Boom()
        }.throttle(for: .seconds(60), latest: latest, clock: clock)

        let task = Task(executorPreference: executor) {
            defer { withExtendedLifetime(executor) {} }
            try await flow.collect { value in
                recorded.record(value)
                if value == 1 { firstReceived.fire() }
            }
        }

        #expect(await task.returns(safetyNet: .seconds(5)), "collect did not return after the upstream error")
        await #expect(throws: Boom.self) { try await task.value }
        #expect(clock.sleeperCount == 0, "the window timer is still pending")
        #expect(recorded.elements == [1])

        await clock.advance(by: .seconds(120))
        #expect(recorded.elements == [1], "a held value was emitted after the error")
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("an upstream error suppresses a buffered emission after cancel")
    func upstreamErrorSuppressesBufferedEmissionAfterCancel() async throws {
        let clock = TestClock()
        let recorded = Recorder<Int>()
        let downstreamParked = Signal()
        let windowElapsed = Signal()
        let secondEmitted = Signal()
        let executor = SerialTaskExecutor()

        let flow = ThrowingFlow<Int> { downstream in
            // Emitted immediately; starts the 1s timer on the clock.
            try await downstream.emit(1)
            guard await downstreamParked.fires(safetyNet: .seconds(5)) else { return }
            // Held in the window.
            try await downstream.emit(2)
            secondEmitted.fire()
            guard await windowElapsed.fires(safetyNet: .seconds(5)) else { return }
            // Buffers 3 into state.stream, and synchronises strictly after windowExpired has run.
            try await downstream.emit(3)
            throw Boom()
        }.throttle(for: .seconds(1), clock: clock)

        let task = Task(executorPreference: executor) {
            defer { withExtendedLifetime(executor) {} }
            try await flow.collect { value in
                recorded.record(value)
                if value == 1 {
                    downstreamParked.fire()
                    await parkUntilCancelled()
                }
            }
        }

        try #require(await downstreamParked.fires(safetyNet: .seconds(5)), "downstream never parked on the first value")
        try #require(await clock.registersSleepers(1), "the window timer never registered")
        try #require(await secondEmitted.fires(safetyNet: .seconds(5)), "upstream never emitted the held value")
        await clock.advance(by: .seconds(1))
        try #require(await clock.registersNoSleepers(), "the window timer did not fire")
        windowElapsed.fire()

        #expect(await task.returns(safetyNet: .seconds(5)), "collect did not return after the upstream error")
        await #expect(throws: Boom.self) { try await task.value }
        #expect(clock.sleeperCount == 0, "the window timer is still pending")
        #expect(recorded.elements == [1], "a buffered value was emitted after the upstream error")
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("external cancellation releases the pending timer")
    func externalCancellationReleasesPendingTimer() async throws {
        let clock = TestClock()
        let recorded = Recorder<Int>()
        let firstReceived = Signal()
        let secondEmitted = Signal()
        let upstreamCancelled = Signal()
        let executor = SerialTaskExecutor()

        let flow = ThrowingFlow<Int> { downstream in
            defer { upstreamCancelled.fire() }
            try await downstream.emit(1)
            try await downstream.emit(2)
            secondEmitted.fire()
            await parkUntilCancelled()
        }.throttle(for: .seconds(60), clock: clock)

        let task = Task(executorPreference: executor) {
            defer { withExtendedLifetime(executor) {} }
            try await flow.collect { value in
                recorded.record(value)
                if value == 1 { firstReceived.fire() }
            }
        }

        #expect(await firstReceived.fires(safetyNet: .seconds(5)), "the first value never arrived")
        #expect(await secondEmitted.fires(safetyNet: .seconds(5)), "the second value was never emitted")
        #expect(await clock.registersSleepers(1), "the window timer never registered")

        task.cancel()
        #expect(await task.returns(safetyNet: .seconds(5)), "collect did not return after the cancel")
        if case .failure(let error) = await task.result {
            #expect(error is CancellationError, "unexpected error after the cancel: \(error)")
        }
        #expect(await upstreamCancelled.fires(safetyNet: .seconds(5)), "the open upstream was never cancelled")
        #expect(clock.sleeperCount == 0, "the window timer is still pending")
        #expect(recorded.elements == [1])
    }
}
