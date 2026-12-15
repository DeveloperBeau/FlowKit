import Testing
import FlowCore
import FlowTesting
import FlowTestSupport
@testable import FlowHotStreams

/// A collector running in its own task. It records what it receives and
/// reports when `collect` returns.
private final class RunningCollector: Sendable {
    let received = Recorder<Int>()
    let returned = Signal()
    private let task: Task<Void, Never>

    /// - Parameter onValue: Runs for each value after it is recorded, so a
    ///   test can hold the collector inside its action.
    init(_ flow: Flow<Int>, onValue: @escaping @Sendable (Int) async -> Void = { _ in }) {
        let received = received
        let returned = returned
        task = Task {
            await flow.collect { value in
                received.record(value)
                await onValue(value)
            }
            returned.fire()
        }
    }

    func cancel() { task.cancel() }
}

/// Deterministic generator so a fuzz run can be repeated from the printed seed.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("MutableSharedFlow close")
struct MutableSharedFlowCloseTests {
    private static let fuzzSeed: UInt64 = 20_261_124

    @Test("close returns every collector after it has received all emitted values")
    func closeCompletesCollectorsAfterTheirValues() async throws {
        let flow = MutableSharedFlow<Int>()
        let first = RunningCollector(flow.asFlow())
        let second = RunningCollector(flow.asFlow())
        try await flow.waitForSubscribers(2)

        await flow.emit(1)
        await flow.emit(2)
        await flow.emit(3)
        await flow.close()

        #expect(await first.returned.fires(), "first collector did not return after close")
        #expect(await second.returned.fires(), "second collector did not return after close")
        #expect(first.received.elements == [1, 2, 3])
        #expect(second.received.elements == [1, 2, 3])
    }

    @Test("an open flow keeps its collector suspended")
    func openFlowDoesNotComplete() async throws {
        let flow = MutableSharedFlow<Int>()
        let collector = RunningCollector(flow.asFlow())
        defer { collector.cancel() }
        try await flow.waitForSubscribers(1)

        await flow.emit(1)
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received emitted value"
        )

        #expect(!(await collector.returned.firesWithinHops()), "collector returned without a close")
    }

    @Test("close lets a slow collector drain the values buffered for it")
    func closeDrainsBufferedValues() async throws {
        let flow = MutableSharedFlow<Int>()
        let gate = Signal()
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        try await flow.waitForSubscribers(1)

        await flow.emit(1)
        await flow.emit(2)
        await flow.emit(3)
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "slow collector never received first value"
        )
        await flow.close()

        #expect(!(await collector.returned.firesWithinHops()), "collector returned before it drained")
        gate.fire()
        #expect(await collector.returned.fires(), "slow collector did not return after close")
        #expect(collector.received.elements == [1, 2, 3])
    }

    @Test("a collector that attaches after close returns at once without the replay")
    func lateCollectorCompletesAtOnce() async {
        let flow = MutableSharedFlow<Int>(replay: 2)
        await flow.emit(1)
        await flow.emit(2)
        await flow.close()

        let late = RunningCollector(flow.asFlow())

        #expect(await late.returned.fires(), "late collector did not return on a closed flow")
        #expect(late.received.elements == [])
        #expect(await flow.subscriptionCount == 0)
    }

    @Test("closing twice is harmless")
    func closeIsIdempotent() async throws {
        let flow = MutableSharedFlow<Int>()
        let collector = RunningCollector(flow.asFlow())
        try await flow.waitForSubscribers(1)
        await flow.emit(1)

        await flow.close()
        await flow.close()

        #expect(await collector.returned.fires(), "collector did not return after two closes")
        #expect(collector.received.elements == [1])
        let late = RunningCollector(flow.asFlow())
        #expect(await late.returned.fires(), "late collector did not return after two closes")
    }

    @Test("emit after close delivers nothing and leaves the replay cache alone")
    func emitAfterCloseIsIgnored() async throws {
        let flow = MutableSharedFlow<Int>(replay: 1)
        let gate = Signal()
        // Held inside its action, so it is still collecting when the late emit runs.
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        try await flow.waitForSubscribers(1)
        await flow.emit(1)
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received initial value"
        )
        await flow.close()

        await flow.emit(2)
        gate.fire()

        #expect(await collector.returned.fires(), "collector did not return after close")
        #expect(collector.received.elements == [1])
        #expect(await flow.replayCache == [1])
    }

    @Test("tryEmit after close returns false, delivers nothing and leaves the replay cache alone")
    func tryEmitAfterCloseIsRefused() async throws {
        let flow = MutableSharedFlow<Int>(replay: 1)
        let gate = Signal()
        // Held inside its action, so it is still collecting when the late tryEmit runs.
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        try await flow.waitForSubscribers(1)
        #expect(flow.tryEmit(1), "an open flow accepts the value")
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received initial value"
        )
        await flow.close()

        #expect(!flow.tryEmit(2), "a closed flow must refuse the value")
        gate.fire()

        #expect(await collector.returned.fires(), "collector did not return after close")
        #expect(collector.received.elements == [1])
        #expect(await flow.replayCache == [1])
    }

    @Test("tryEmit on a closed flow that never had a value keeps the replay cache empty")
    func tryEmitAfterCloseKeepsEmptyReplayCache() async {
        let flow = MutableSharedFlow<Int>(replay: 2)
        await flow.close()

        #expect(!flow.tryEmit(1))
        #expect(await flow.replayCache.isEmpty)
    }

    @Test("tryEmit racing close reaches every collector and the replay cache, or none of them")
    func tryEmitRacingClose() async throws {
        for _ in 0..<20 {
            let flow = MutableSharedFlow<Int>()
            let collectors = (0..<4).map { _ in RunningCollector(flow.asFlow()) }
            try await flow.waitForSubscribers(4)

            let results = await withTaskGroup(of: [Bool].self) { group in
                // One publisher, so the order of its values is fixed.
                group.addTask { (0..<2000).map { flow.tryEmit($0) } }
                for _ in 0..<4 {
                    group.addTask {
                        await flow.close()
                        return []
                    }
                }
                return await group.reduce(into: []) { $0 += $1 }
            }
            let accepted = results.filter { $0 }.count
            #expect(results == (0..<2000).map { $0 < accepted }, "a value was accepted after one was refused")
            #expect(!flow.tryEmit(-1))

            for collector in collectors {
                #expect(await collector.returned.fires(), "collector did not return after racing closes")
                // Every accepted value arrived, and no refused value did.
                #expect(collector.received.elements == Array(0..<accepted))
            }
            #expect(await flow.subscriptionCount == 0)
        }
    }

    @Test("tryEmit racing close leaves the last accepted value in the replay cache")
    func tryEmitRacingCloseKeepsReplayCacheAtLastAcceptedValue() async {
        for _ in 0..<20 {
            let flow = MutableSharedFlow<Int>(replay: 1)

            let accepted = await withTaskGroup(of: Int.self) { group in
                group.addTask { (0..<2000).filter { flow.tryEmit($0) }.count }
                group.addTask {
                    await flow.close()
                    return 0
                }
                return await group.reduce(0, +)
            }

            #expect(!flow.tryEmit(-1))
            #expect(await flow.replayCache == Array((0..<accepted).suffix(1)))
        }
    }

    @Test("emit and tryEmit mixed with close reach every collector in one common order")
    func emitAndTryEmitMixedWithClose() async throws {
        for _ in 0..<20 {
            let flow = MutableSharedFlow<Int>()
            let collectors = (0..<4).map { _ in RunningCollector(flow.asFlow()) }
            try await flow.waitForSubscribers(4)

            let acceptedOdds = await withTaskGroup(of: Int.self) { group in
                // Even values through emit, odd values through tryEmit, so
                // each publisher has a fixed order of its own.
                group.addTask {
                    for value in 0..<1000 { await flow.emit(value * 2) }
                    return 0
                }
                group.addTask { (0..<1000).filter { flow.tryEmit($0 * 2 + 1) }.count }
                group.addTask {
                    await flow.close()
                    return 0
                }
                return await group.reduce(0, +)
            }
            await flow.emit(-2)
            #expect(!flow.tryEmit(-1))

            var sequences: [[Int]] = []
            for collector in collectors {
                #expect(await collector.returned.fires(), "collector did not return after close")
                sequences.append(collector.received.elements)
            }
            let common = sequences.first ?? []
            #expect(sequences.allSatisfy { $0 == common }, "collectors disagree on the order")
            let evens = common.filter { $0.isMultiple(of: 2) }
            let odds = common.filter { !$0.isMultiple(of: 2) }
            #expect(evens == (0..<evens.count).map { $0 * 2 })
            #expect(odds == (0..<acceptedOdds).map { $0 * 2 + 1 })
        }
    }

    @Test("waitForSubscribers(atMost: 0) returns after close")
    func closeReleasesAtMostWaiter() async throws {
        let flow = MutableSharedFlow<Int>()
        let gate = Signal()
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        defer { gate.fire() }
        try await flow.waitForSubscribers(1)
        let emptied = Signal()
        let waiter = Task {
            try await flow.waitForSubscribers(atMost: 0)
            emptied.fire()
        }
        defer { waiter.cancel() }
        #expect(!(await emptied.firesWithinHops()), "waiter returned with a collector attached")

        await flow.close()

        #expect(await emptied.fires(), "atMost 0 waiter stayed parked after close")
        #expect(await flow.subscriptionCount == 0)
        _ = collector
    }

    @Test("close reaches collectors of the read-only view")
    func closeCompletesReadOnlyViewCollectors() async throws {
        let flow = MutableSharedFlow<Int>()
        let collector = RunningCollector(flow.asSharedFlow().asFlow())
        try await flow.waitForSubscribers(1)
        await flow.emit(7)

        await flow.close()

        #expect(await collector.returned.fires(), "view collector did not return after close")
        #expect(collector.received.elements == [7])
    }

    @Test("a collector cancelled before close does not disturb close")
    func closeAfterCollectorCancellation() async throws {
        let flow = MutableSharedFlow<Int>()
        let cancelled = RunningCollector(flow.asFlow())
        let kept = RunningCollector(flow.asFlow())
        try await flow.waitForSubscribers(2)
        cancelled.cancel()
        try await flow.waitForSubscribers(atMost: 1)
        await flow.emit(1)

        await flow.close()

        #expect(await kept.returned.fires(), "remaining collector did not return after close")
        #expect(kept.received.elements == [1])
    }

    @Test("emitters racing close never deliver out of order, and every collector returns")
    func concurrentEmittersAndClosers() async throws {
        let flow = MutableSharedFlow<Int>()
        let collectors = (0..<4).map { _ in RunningCollector(flow.asFlow()) }
        try await flow.waitForSubscribers(4)

        await withTaskGroup(of: Void.self) { group in
            // One emitter, so the order of its values is fixed.
            group.addTask {
                for value in 0..<500 { await flow.emit(value) }
            }
            for _ in 0..<4 {
                group.addTask { await flow.close() }
            }
        }
        await flow.emit(-1)

        for collector in collectors {
            #expect(await collector.returned.fires(), "collector did not return after racing closes")
            let received = collector.received.elements
            // Whatever arrived before the close is a prefix of the emitted sequence.
            #expect(received == Array(0..<received.count))
        }
        #expect(await flow.subscriptionCount == 0)
    }

    @Test("seeded fuzz: collectors get exactly the values emitted while attached, then return")
    func seededFuzzOfEmitThenClose() async throws {
        print("MutableSharedFlow close fuzz seed: \(Self.fuzzSeed)")
        var generator = SplitMix64(state: Self.fuzzSeed)

        for _ in 0..<40 {
            let collectorCount = Int.random(in: 0...5, using: &generator)
            let valueCount = [0, 1, 3, 64, 2000].randomElement(using: &generator) ?? 0
            let ignoredCount = Int.random(in: 0...3, using: &generator)
            let flow = MutableSharedFlow<Int>(replay: Int.random(in: 0...2, using: &generator))
            let collectors = (0..<collectorCount).map { _ in RunningCollector(flow.asFlow()) }
            try await flow.waitForSubscribers(collectorCount)

            for value in 0..<valueCount { await flow.emit(value) }
            await flow.close()
            for value in 0..<ignoredCount { await flow.emit(-1 - value) }

            for collector in collectors {
                #expect(await collector.returned.fires(), "collector did not return after close")
                #expect(collector.received.elements == Array(0..<valueCount))
            }
        }
    }
}

@Suite("MutableStateFlow close")
struct MutableStateFlowCloseTests {
    private static let fuzzSeed: UInt64 = 20_261_125

    @Test("close returns every collector after it has received all updates")
    func closeCompletesCollectorsAfterTheirValues() async throws {
        let flow = MutableStateFlow(0)
        let first = RunningCollector(flow.asFlow())
        let second = RunningCollector(flow.asFlow())
        try await flow.waitForSubscribers(2)
        try #require(
            await first.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "first collector never received initial value"
        )
        try #require(
            await second.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "second collector never received initial value"
        )

        flow.value = 1
        flow.value = 2
        flow.value = 3
        flow.close()

        #expect(await first.returned.fires(), "first collector did not return after close")
        #expect(await second.returned.fires(), "second collector did not return after close")
        #expect(first.received.elements == [0, 1, 2, 3])
        #expect(second.received.elements == [0, 1, 2, 3])
    }

    @Test("an open flow keeps its collector suspended")
    func openFlowDoesNotComplete() async throws {
        let flow = MutableStateFlow(0)
        let collector = RunningCollector(flow.asFlow())
        defer { collector.cancel() }
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received initial value"
        )

        #expect(!(await collector.returned.firesWithinHops()), "collector returned without a close")
    }

    @Test("close lets a slow collector drain the updates buffered for it")
    func closeDrainsBufferedValues() async throws {
        let flow = MutableStateFlow(0)
        let gate = Signal()
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "slow collector never received initial value"
        )

        flow.value = 1
        flow.value = 2
        flow.close()

        #expect(!(await collector.returned.firesWithinHops()), "collector returned before it drained")
        gate.fire()
        #expect(await collector.returned.fires(), "slow collector did not return after close")
        #expect(collector.received.elements == [0, 1, 2])
    }

    @Test("a collector that attaches after close receives the last value, then returns")
    func lateCollectorGetsLastValueThenCompletes() async throws {
        let flow = MutableStateFlow(0)
        flow.value = 5
        flow.close()

        let late = RunningCollector(flow.asFlow())

        #expect(await late.returned.fires(), "late collector did not return on a closed flow")
        #expect(late.received.elements == [5])
        try await flow.waitForSubscribers(atMost: 0)
        #expect(await flow.subscriptionCount == 0)
    }

    @Test("closing twice is harmless")
    func closeIsIdempotent() async throws {
        let flow = MutableStateFlow(0)
        let collector = RunningCollector(flow.asFlow())
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received initial value"
        )

        flow.close()
        flow.close()

        #expect(await collector.returned.fires(), "collector did not return after two closes")
        #expect(collector.received.elements == [0])
        let late = RunningCollector(flow.asFlow())
        #expect(await late.returned.fires(), "late collector did not return after two closes")
        #expect(late.received.elements == [0])
    }

    @Test("writes after close change nothing and deliver nothing")
    func writesAfterCloseAreIgnored() async throws {
        let flow = MutableStateFlow(1)
        let gate = Signal()
        // Held inside its action, so it is still collecting when the late writes run.
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received initial value"
        )
        flow.close()

        flow.value = 2
        flow.send(3)
        #expect(!flow.compareAndSet(expected: 1, newValue: 4))
        #expect(flow.value == 1)
        gate.fire()

        #expect(await collector.returned.fires(), "collector did not return after close")
        #expect(collector.received.elements == [1])
        #expect(flow.value == 1)
    }

    @Test("the update family returns the last value on a closed flow without running the transform")
    func updateFamilyOnClosedFlow() async {
        let flow = MutableStateFlow(1)
        flow.close()
        let transformRuns = Recorder<Int>()
        let finished = Signal()
        let results = Recorder<Int>()

        // Off the test task, so a retry loop that never ends fails by name.
        Task.detached {
            flow.update { transformRuns.record($0); return $0 + 1 }
            results.record(flow.getAndUpdate { transformRuns.record($0); return $0 + 1 })
            results.record(flow.updateAndGet { transformRuns.record($0); return $0 + 1 })
            finished.fire()
        }

        #expect(await finished.fires(), "an update on a closed flow did not return")
        #expect(results.elements == [1, 1])
        #expect(transformRuns.elements == [])
        #expect(flow.value == 1)
    }

    @Test("compareAndSet to the current value still reports a match on a closed flow")
    func compareAndSetNoChangeOnClosedFlow() {
        let flow = MutableStateFlow(1)
        flow.close()

        #expect(flow.compareAndSet(expected: 1, newValue: 1))
        #expect(!flow.compareAndSet(expected: 2, newValue: 1))
    }

    @Test("waitForSubscribers(atMost: 0) returns after close")
    func closeReleasesAtMostWaiter() async throws {
        let flow = MutableStateFlow(0)
        let gate = Signal()
        let collector = RunningCollector(flow.asFlow()) { _ in await gate.wait() }
        defer { gate.fire() }
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "collector never received initial value"
        )
        let emptied = Signal()
        let waiter = Task {
            try await flow.waitForSubscribers(atMost: 0)
            emptied.fire()
        }
        defer { waiter.cancel() }
        #expect(!(await emptied.firesWithinHops()), "waiter returned with a collector attached")

        flow.close()

        #expect(await emptied.fires(), "atMost 0 waiter stayed parked after close")
        #expect(await flow.subscriptionCount == 0)
    }

    @Test("close reaches collectors of the read-only view, and the view still reads the last value")
    func closeCompletesReadOnlyViewCollectors() async throws {
        let flow = MutableStateFlow(0)
        let view = flow.asStateFlow()
        let collector = RunningCollector(view.asFlow())
        try #require(
            await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "view collector never received initial value"
        )
        flow.value = 9

        flow.close()

        #expect(await collector.returned.fires(), "view collector did not return after close")
        #expect(collector.received.elements == [0, 9])
        #expect(view.value == 9)
    }

    @Test("a collector cancelled before close does not disturb close")
    func closeAfterCollectorCancellation() async throws {
        let flow = MutableStateFlow(0)
        let cancelled = RunningCollector(flow.asFlow())
        let kept = RunningCollector(flow.asFlow())
        try await flow.waitForSubscribers(2)
        try #require(
            await kept.received.records(atLeast: 1, safetyNet: .seconds(5)),
            "kept collector never received initial value"
        )
        cancelled.cancel()
        try await flow.waitForSubscribers(atMost: 1)
        flow.value = 1

        flow.close()

        #expect(await kept.returned.fires(), "remaining collector did not return after close")
        #expect(kept.received.elements == [0, 1])
    }

    @Test("writers racing close leave every collector on the final value, in order")
    func concurrentWritersAndClosers() async throws {
        let flow = MutableStateFlow(0)
        let collectors = (0..<4).map { _ in RunningCollector(flow.asFlow()) }
        for (index, collector) in collectors.enumerated() {
            try #require(
                await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
                "collector \(index) never received initial value"
            )
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<500 { flow.update { $0 + 1 } }
                }
            }
            for _ in 0..<4 {
                group.addTask { flow.close() }
            }
        }
        let final = flow.value
        flow.value = -1

        #expect(flow.value == final)
        for collector in collectors {
            #expect(await collector.returned.fires(), "collector did not return after racing closes")
            let received = collector.received.elements
            // Every applied increment was delivered, so nothing is skipped or reordered.
            #expect(received == Array(0...final))
        }
    }

    @Test("seeded fuzz: collectors get every update made before close, then return")
    func seededFuzzOfUpdateThenClose() async throws {
        print("MutableStateFlow close fuzz seed: \(Self.fuzzSeed)")
        var generator = SplitMix64(state: Self.fuzzSeed)

        for _ in 0..<40 {
            let collectorCount = Int.random(in: 0...5, using: &generator)
            let updateCount = [0, 1, 3, 64, 2000].randomElement(using: &generator) ?? 0
            let ignoredCount = Int.random(in: 0...3, using: &generator)
            let flow = MutableStateFlow(0)
            let collectors = (0..<collectorCount).map { _ in RunningCollector(flow.asFlow()) }
            for (index, collector) in collectors.enumerated() {
                try #require(
                    await collector.received.records(atLeast: 1, safetyNet: .seconds(5)),
                    "collector \(index) never received initial value"
                )
            }

            for value in 0..<updateCount { flow.value = value + 1 }
            flow.close()
            for value in 0..<ignoredCount { flow.value = -1 - value }

            #expect(flow.value == updateCount)
            for collector in collectors {
                #expect(await collector.returned.fires(), "collector did not return after close")
                #expect(collector.received.elements == Array(0...updateCount))
            }
        }
    }
}
