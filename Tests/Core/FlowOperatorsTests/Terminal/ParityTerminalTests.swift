import Testing
import FlowCore
import FlowSharedModels
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowOperators

@Suite("last / count / contains / allSatisfy terminals")
struct ParityTerminalTests {
    @Test("last returns the final value")
    func lastValue() async {
        #expect(await Flow(of: 1, 2, 3).last() == 3)
    }

    @Test("last on an empty flow returns nil")
    func lastEmpty() async {
        #expect(await Flow<Int>.empty.last() == nil)
    }

    @Test("count returns the number of emissions")
    func countValues() async {
        #expect(await Flow(0..<500).count() == 500)
        #expect(await Flow<Int>.empty.count() == 0)
    }

    @Test("contains(where:) finds a match and reports absence")
    func containsWhere() async {
        #expect(await Flow(of: 1, 2, 3).contains(where: { $0 == 2 }))
        #expect(await !Flow(of: 1, 2, 3).contains(where: { $0 == 9 }))
    }

    @Test("allSatisfy holds for all-matching, fails on one miss, and is true for empty")
    func allSatisfyCases() async {
        #expect(await Flow(of: 2, 4, 6).allSatisfy { $0.isMultiple(of: 2) })
        #expect(await !Flow(of: 2, 3, 6).allSatisfy { $0.isMultiple(of: 2) })
        #expect(await Flow<Int>.empty.allSatisfy { _ in false })
    }
}

@Suite("onEmpty operator")
struct OnEmptyTests {
    @Test("onEmpty emits the fallback when the flow completes without values")
    func fallbackOnEmpty() async {
        let result = await Flow<Int>.empty
            .onEmpty { collector in await collector.emit(42) }
            .toArray()
        #expect(result == [42])
    }

    @Test("onEmpty stays silent when the flow emits")
    func silentWhenNonEmpty() async {
        let invoked = Mutex(false)
        let result = await Flow(of: 1)
            .onEmpty { _ in invoked.withLock { $0 = true } }
            .toArray()
        #expect(result == [1])
        #expect(!invoked.withLock { $0 })
    }

    @Test("a failing upstream rethrows without invoking onEmpty")
    func errorSkipsOnEmpty() async throws {
        struct Bad: Error, Equatable {}
        let invoked = Mutex(false)
        let flow = ThrowingFlow<Int> { _ in throw Bad() }
            .onEmpty { _ in invoked.withLock { $0 = true } }
        try await ProbeScope.run { scope in
            let tester = scope.probe(flow)
            try await tester.expectError(Bad())
        }
        #expect(!invoked.withLock { $0 })
    }
}

@Suite("Collector.emitAll")
struct EmitAllTests {
    @Test("emitAll splices another flow's values into a flow body")
    func splicesValues() async {
        let combined = Flow<Int> { collector in
            await collector.emit(0)
            await collector.emitAll(Flow(of: 1, 2))
            await collector.emit(3)
        }
        #expect(await combined.toArray() == [0, 1, 2, 3])
    }

    @Test("ThrowingCollector.emitAll rethrows the spliced flow's error")
    func splicedErrorPropagates() async throws {
        struct Bad: Error, Equatable {}
        let combined = ThrowingFlow<Int> { collector in
            try await collector.emit(0)
            try await collector.emitAll(ThrowingFlow { inner in
                try await inner.emit(1)
                throw Bad()
            })
        }
        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            try await tester.expectValue(0)
            try await tester.expectValue(1)
            try await tester.expectError(Bad())
        }
    }

    @Test("emitAll of an empty flow returns immediately and the body continues")
    func emptyFlowReturnsImmediately() async {
        let combined = Flow<Int> { collector in
            await collector.emit(0)
            await collector.emitAll(Flow<Int>.empty)
            await collector.emit(1)
        }
        #expect(await combined.toArray() == [0, 1])
    }

    @Test("ThrowingCollector.emitAll of an empty flow returns immediately")
    func throwingEmptyFlowReturnsImmediately() async throws {
        let combined = ThrowingFlow<Int> { collector in
            try await collector.emit(0)
            try await collector.emitAll(ThrowingFlow<Int> { _ in })
            try await collector.emit(1)
        }
        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            try await tester.expectValue(0)
            try await tester.expectValue(1)
            try await tester.expectCompletion()
        }
    }

    @Test("cancellation mid-emitAll stops the inner collection promptly")
    func cancellationStopsInnerCollection() async throws {
        let inner = MutableSharedFlow<Int>(replay: 0)
        let received = Recorder<Int>()

        let outer = Flow<Int> { collector in
            await collector.emitAll(inner.asFlow())
        }
        let subscriber = Task {
            await outer.collect { value in
                received.record(value)
            }
        }
        try await inner.waitForSubscribers(1)

        await inner.emit(1)
        await inner.emit(2)
        try #require(await received.records(atLeast: 2, safetyNet: .seconds(5)), "outer flow never received both inner values")

        subscriber.cancel()
        // The cancelled subscriber must detach from the inner flow; emissions
        // after that must not be delivered.
        try await inner.waitForSubscribers(atMost: 0)
        #expect(await inner.subscriptionCount == 0, "cancellation must tear down the inner subscription")

        await inner.emit(3)
        for _ in 0..<100 { await Task.yield() }
        #expect(received.elements == [1, 2], "no delivery after cancellation")
    }

    @Test("first(where:) on a hot flow returns nil when the flow closes with no match")
    func firstWhereReturnsNilWhenHotFlowCloses() async throws {
        let shared = MutableSharedFlow<Int>()
        let searching = Task { await shared.asFlow().first(where: { $0 > 10 }) }
        try await shared.waitForSubscribers(1)
        shared.tryEmit(1)
        shared.tryEmit(2)
        await shared.close()

        let match = try await withThrowingTimeout(.seconds(30), clock: ContinuousClock()) {
            await searching.value
        }
        #expect(match == nil)
    }

    @Test("first() on a closed hot flow returns at once: nil for a shared flow, the last value for a state flow")
    func firstOnClosedHotFlow() async throws {
        let shared = MutableSharedFlow<Int>(replay: 1)
        shared.tryEmit(1)
        await shared.close()
        let state = MutableStateFlow(7)
        state.close()

        let (sharedFirst, stateFirst) = try await withThrowingTimeout(.seconds(30), clock: ContinuousClock()) {
            (await shared.asFlow().first(), await state.asFlow().first())
        }
        #expect(sharedFirst == nil)
        #expect(stateFirst == 7)
    }
}

private struct TerminalBoom: Error, Equatable {
    let code: Int
}

private struct TerminalSplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("ThrowingFlow terminal operators", .timeLimit(.minutes(1)))
struct ThrowingFlowTerminalTests {
    @Test("toArray collects all values in order")
    func toArrayCollectsValues() async throws {
        let values = try await ThrowingFlow(of: 10, 20, 30).toArray()
        #expect(values == [10, 20, 30])
    }

    @Test("toArray returns empty array on empty flow")
    func toArrayEmpty() async throws {
        let values = try await ThrowingFlow<Int>.empty.toArray()
        #expect(values.isEmpty)
    }

    @Test("toArray rethrows upstream error")
    func toArrayRethrowsError() async {
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw TerminalBoom(code: 1)
        }
        await #expect(throws: TerminalBoom(code: 1)) {
            _ = try await flow.toArray()
        }
    }

    @Test("last returns the final emitted value")
    func lastReturnsFinalValue() async throws {
        let value = try await ThrowingFlow(of: "a", "b", "c").last()
        #expect(value == "c")
    }

    @Test("last returns nil on empty flow")
    func lastEmpty() async throws {
        let value = try await ThrowingFlow<Int>.empty.last()
        #expect(value == nil)
    }

    @Test("last rethrows upstream error")
    func lastRethrowsError() async {
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw TerminalBoom(code: 2)
        }
        await #expect(throws: TerminalBoom(code: 2)) {
            _ = try await flow.last()
        }
    }

    @Test("count returns the number of emitted values")
    func countReturnsTotal() async throws {
        let total = try await ThrowingFlow(of: 1, 2, 3, 4).count()
        #expect(total == 4)
        let empty = try await ThrowingFlow<Int>.empty.count()
        #expect(empty == 0)
    }

    @Test("count rethrows upstream error")
    func countRethrowsError() async {
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw TerminalBoom(code: 3)
        }
        await #expect(throws: TerminalBoom(code: 3)) {
            _ = try await flow.count()
        }
    }

    @Test("reduce accumulates values and returns initialResult when empty")
    func reduceAccumulates() async throws {
        let sum = try await ThrowingFlow(of: 1, 2, 3, 4).reduce(0) { $0 + $1 }
        #expect(sum == 10)
        let empty = try await ThrowingFlow<Int>.empty.reduce(99) { $0 + $1 }
        #expect(empty == 99)
    }

    @Test("reduce rethrows upstream and accumulator errors")
    func reduceRethrowsErrors() async {
        let failingUpstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw TerminalBoom(code: 4)
        }
        await #expect(throws: TerminalBoom(code: 4)) {
            _ = try await failingUpstream.reduce(0) { $0 + $1 }
        }

        await #expect(throws: TerminalBoom(code: 5)) {
            _ = try await ThrowingFlow(of: 1, 2, 3).reduce(0) { acc, value in
                if value == 2 { throw TerminalBoom(code: 5) }
                return acc + value
            }
        }
    }

    @Test("exactlyOne returns the sole emitted value")
    func exactlyOneSucceeds() async throws {
        let value = try await ThrowingFlow(of: 42).exactlyOne()
        #expect(value == 42)
    }

    @Test("exactlyOne throws ExactlyOneError on zero or multiple values and rethrows upstream error")
    func exactlyOneFailurePaths() async {
        do {
            _ = try await ThrowingFlow<Int>.empty.exactlyOne()
            Issue.record("expected ExactlyOneError for empty flow")
        } catch let error as ExactlyOneError {
            #expect(error.count == 0)
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        do {
            _ = try await ThrowingFlow(of: 1, 2, 3).exactlyOne()
            Issue.record("expected ExactlyOneError for multi-value flow")
        } catch let error as ExactlyOneError {
            #expect(error.count == 3)
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let failing = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw TerminalBoom(code: 6)
        }
        await #expect(throws: TerminalBoom(code: 6)) {
            _ = try await failing.exactlyOne()
        }
    }

    @Test("collectLatest cancels superseded action and completes the latest")
    func collectLatestCancelsSuperseded() async throws {
        let firstStarted = Signal()
        let firstCancelled = Signal()
        let completed = Recorder<Int>()

        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            try #require(await firstStarted.fires(safetyNet: .seconds(5)), "first action never started")
            try await collector.emit(2)
        }

        try await flow.collectLatest { value in
            if value == 1 {
                firstStarted.fire()
                await parkUntilCancelled()
                if Task.isCancelled { firstCancelled.fire() }
                return
            }
            completed.record(value)
        }

        try #require(await firstCancelled.fires(safetyNet: .seconds(5)), "first action was never cancelled")
        #expect(completed.elements == [2])
    }

    @Test("collectLatest rethrows active action error while upstream stays open")
    func collectLatestRethrowsActionErrorWithOpenUpstream() async throws {
        let upstreamCancelled = Signal()
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }
        let task = Task {
            try await flow.collectLatest { _ in
                throw TerminalBoom(code: 7)
            }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "action error was held by the open upstream")
        await #expect(throws: TerminalBoom(code: 7)) { try await task.value }
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "open upstream was never cancelled")
    }

    @Test("collectLatest rethrows upstream error and cancels active action")
    func collectLatestRethrowsUpstreamError() async throws {
        let actionStarted = Signal()
        let actionCancelled = Signal()
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            try #require(await actionStarted.fires(safetyNet: .seconds(5)), "action never started")
            throw TerminalBoom(code: 8)
        }
        let task = Task {
            try await flow.collectLatest { _ in
                actionStarted.fire()
                await parkUntilCancelled()
                if Task.isCancelled { actionCancelled.fire() }
            }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "upstream error was held by the parked action")
        await #expect(throws: TerminalBoom(code: 8)) { try await task.value }
        try #require(await actionCancelled.fires(safetyNet: .seconds(5)), "parked action was never cancelled")
    }

    @Test("contains short-circuits and cancels upstream on first match")
    func containsShortCircuits() async throws {
        let upstreamCancelled = Signal()
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            try await collector.emit(2)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }
        let found = try await flow.contains { $0 == 2 }
        #expect(found)
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "upstream was not cancelled after match")

        let missing = try await ThrowingFlow(of: 1, 2, 3).contains { $0 == 9 }
        #expect(!missing)
    }

    @Test("contains rethrows upstream and predicate errors")
    func containsRethrowsErrors() async {
        let failing = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw TerminalBoom(code: 9)
        }
        await #expect(throws: TerminalBoom(code: 9)) {
            _ = try await failing.contains { $0 == 99 }
        }
        await #expect(throws: TerminalBoom(code: 10)) {
            _ = try await ThrowingFlow(of: 1, 2).contains { _ in throw TerminalBoom(code: 10) }
        }
    }

    @Test("allSatisfy short-circuits on first mismatch and returns true when empty")
    func allSatisfyShortCircuitsAndEmpty() async throws {
        let upstreamCancelled = Signal()
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(2)
            try await collector.emit(3)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }
        let result = try await flow.allSatisfy { $0.isMultiple(of: 2) }
        #expect(!result)
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "upstream was not cancelled after mismatch")

        #expect(try await ThrowingFlow(of: 2, 4, 6).allSatisfy { $0.isMultiple(of: 2) })
        #expect(try await ThrowingFlow<Int>.empty.allSatisfy { _ in false })
    }

    @Test("allSatisfy rethrows upstream and predicate errors")
    func allSatisfyRethrowsErrors() async {
        let failing = ThrowingFlow<Int> { collector in
            try await collector.emit(2)
            throw TerminalBoom(code: 11)
        }
        await #expect(throws: TerminalBoom(code: 11)) {
            _ = try await failing.allSatisfy { $0.isMultiple(of: 2) }
        }
        await #expect(throws: TerminalBoom(code: 12)) {
            _ = try await ThrowingFlow(of: 2, 4).allSatisfy { _ in throw TerminalBoom(code: 12) }
        }
    }

    @Test("Seeded fuzz: ThrowingFlow terminals match Array reference semantics")
    func seededFuzzMatchesArrayReference() async throws {
        let seed: UInt64 = 20_261_215
        print("ThrowingFlowTerminalTests fuzz seed: \(seed)")
        var rng = TerminalSplitMix64(state: seed)

        for round in 0..<100 {
            let len = Int.random(in: 0...15, using: &rng)
            var values: [Int] = []
            values.reserveCapacity(len)
            for _ in 0..<len {
                values.append(Int.random(in: -10...10, using: &rng))
            }
            let shouldFail = Int.random(in: 0...4, using: &rng) == 0
            let expected = values
            let flow = ThrowingFlow<Int> { collector in
                for v in expected {
                    try await collector.emit(v)
                }
                if shouldFail {
                    throw TerminalBoom(code: round)
                }
            }

            if shouldFail {
                await #expect(throws: TerminalBoom(code: round), "toArray round \(round), seed \(seed)") {
                    _ = try await flow.toArray()
                }
                await #expect(throws: TerminalBoom(code: round), "last round \(round), seed \(seed)") {
                    _ = try await flow.last()
                }
                await #expect(throws: TerminalBoom(code: round), "count round \(round), seed \(seed)") {
                    _ = try await flow.count()
                }
                await #expect(throws: TerminalBoom(code: round), "reduce round \(round), seed \(seed)") {
                    _ = try await flow.reduce(0) { $0 + $1 }
                }
            } else {
                #expect(try await flow.toArray() == expected, "toArray round \(round), seed \(seed)")
                #expect(try await flow.last() == expected.last, "last round \(round), seed \(seed)")
                #expect(try await flow.count() == expected.count, "count round \(round), seed \(seed)")
                #expect(try await flow.reduce(0) { $0 + $1 } == expected.reduce(0, +), "reduce round \(round), seed \(seed)")
                #expect(try await flow.contains { $0 > 5 } == expected.contains { $0 > 5 }, "contains round \(round), seed \(seed)")
                #expect(try await flow.allSatisfy { $0 >= -5 } == expected.allSatisfy { $0 >= -5 }, "allSatisfy round \(round), seed \(seed)")
            }
        }
    }
}
