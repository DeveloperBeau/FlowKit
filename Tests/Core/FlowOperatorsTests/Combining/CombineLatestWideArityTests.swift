import Testing
import FlowCore
import FlowSharedModels
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowOperators

@Suite("combineLatest wide arity (4/5/6)")
struct CombineLatestWideArityTests {
    // MARK: - Flow, six sources

    @Test("six-way combineLatest stays silent until every source has emitted")
    func sixWaySilentUntilAllEmit() async throws {
        let sources = (0..<6).map { _ in MutableSharedFlow<Int>(replay: 0) }
        let combined = sources[0].asFlow().combineLatest(
            sources[1].asFlow(),
            sources[2].asFlow(),
            sources[3].asFlow(),
            sources[4].asFlow(),
            sources[5].asFlow()
        ) { a, b, c, d, e, f in a + b + c + d + e + f }

        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            for source in sources {
                try await source.waitForSubscribers(1)
            }

            // Five of six emitted: still silent.
            for (index, source) in sources.dropLast().enumerated() {
                await source.emit(1 << index)
            }
            // The first read below is the sixth source's pairing, so a value
            // emitted early would fail it.

            await sources[5].emit(32)
            try await tester.expectValue(63)

            // One source updates: combined re-emits with the latest of the others.
            await sources[2].emit(0)
            try await tester.expectValue(59)
        }
    }

    @Test("six-way tuple variant carries all components")
    func sixWayTuple() async throws {
        let combined = Flow(of: 1).combineLatest(
            Flow(of: "a"),
            Flow(of: true),
            Flow(of: 2),
            Flow(of: "b"),
            Flow(of: false)
        )
        let first = await combined.first()
        #expect(first?.0 == 1)
        #expect(first?.1 == "a")
        #expect(first?.2 == true)
        #expect(first?.3 == 2)
        #expect(first?.4 == "b")
        #expect(first?.5 == false)
    }

    @Test("six-way combineLatest with a never-emitting source stays silent")
    func sixWayNeverEmittingSourceStaysSilent() async throws {
        let sources = (0..<5).map { _ in MutableSharedFlow<Int>(replay: 0) }
        let never = MutableSharedFlow<Int>(replay: 0)
        let combined = sources[0].asFlow().combineLatest(
            sources[1].asFlow(),
            sources[2].asFlow(),
            sources[3].asFlow(),
            sources[4].asFlow(),
            never.asFlow()
        ) { a, b, c, d, e, f in a + b + c + d + e + f }

        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            for source in sources {
                try await source.waitForSubscribers(1)
            }
            try await never.waitForSubscribers(1)

            for source in sources {
                await source.emit(1)
                await source.emit(2)
            }
            // Nothing yet: the first value is one the late source unlocks, so it
            // carries its 100. The five others settle on 2 each, a sum of 10,
            // and may still be mid-delivery when the first value is formed.
            await never.emit(100)
            let first = try await tester.awaitValue()
            #expect(first >= 100, "a value before the sixth source emitted would be below 100")
            if first != 110 { try await tester.awaitValue(equalTo: 110) }
        }
    }

    @Test("a source completing without emitting completes the combined flow")
    func sourceCompletingWithoutEmittingCompletes() async throws {
        // Kotlin's combine cannot produce a tuple once a source ends valueless;
        // the combined flow completes. Pin that here.
        let live = MutableSharedFlow<Int>(replay: 0)
        let empty = Flow<Int> { _ in }
        let combined = live.asFlow().combineLatest(
            live.asFlow(), live.asFlow(), live.asFlow(), live.asFlow(), empty
        ) { a, b, c, d, e, f in a + b + c + d + e + f }

        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            try await tester.expectCompletion()
        }
    }

    @Test("a source completing after emitting holds its last value")
    func sourceCompletingAfterEmittingHoldsLastValue() async throws {
        let finite = Flow(of: 100)
        let sources = (0..<5).map { _ in MutableSharedFlow<Int>(replay: 0) }
        let combined = finite.combineLatest(
            sources[0].asFlow(),
            sources[1].asFlow(),
            sources[2].asFlow(),
            sources[3].asFlow(),
            sources[4].asFlow()
        ) { a, b, c, d, e, f in a + b + c + d + e + f }

        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            for source in sources {
                try await source.waitForSubscribers(1)
            }
            for source in sources {
                await source.emit(1)
            }
            try await tester.expectValue(105)

            // The completed source's last value stays in the combination.
            await sources[0].emit(2)
            try await tester.expectValue(106)
        }
    }

    @Test("concurrent update storm converges on the final source values with no extra emissions")
    func sixWayUpdateStorm() async throws {
        let sources = (0..<6).map { _ in MutableSharedFlow<Int>(replay: 1) }
        let combined = sources[0].asFlow().combineLatest(
            sources[1].asFlow(),
            sources[2].asFlow(),
            sources[3].asFlow(),
            sources[4].asFlow(),
            sources[5].asFlow()
        ) { a, b, c, d, e, f in [a, b, c, d, e, f] }

        let emissions = Recorder<[Int]>()
        let subscriber = Task {
            await combined.collect { value in
                emissions.record(value)
            }
        }
        for source in sources {
            try await source.waitForSubscribers(1)
        }

        // Each source is hammered by its own task; the last value per source
        // is deterministic (its program order), so the converged combination is too.
        let perSourceFinal = 20
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask {
                    for value in 1...perSourceFinal {
                        await source.emit(value)
                    }
                }
            }
        }

        let expected = Array(repeating: perSourceFinal, count: 6)
        try #require(await emissions.records(safetyNet: .seconds(5)) { $0.last == expected }, "combineLatest never converged on final source values")
        #expect(emissions.last == expected, "the last emission of every source must survive the storm")

        // No duplicate emissions after quiescence.
        let settled = emissions.count
        for _ in 0..<100 { await Task.yield() }
        #expect(emissions.count == settled, "a quiescent combination must not re-emit")

        subscriber.cancel()
    }

    // MARK: - ThrowingFlow, four/five/six sources

    @Test("ThrowingFlow four-way combineLatest combines the latest of all sources")
    func throwingFourWayLatest() async throws {
        let combined = ThrowingFlow(of: 1).combineLatest(
            ThrowingFlow(of: 2),
            ThrowingFlow(of: 4),
            ThrowingFlow(of: 8)
        ) { a, b, c, d in a + b + c + d }
        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            try await tester.expectValue(15)
        }
    }

    @Test("ThrowingFlow five-way tuple variant carries all components")
    func throwingFiveWayTuple() async throws {
        let combined = ThrowingFlow(of: 1).combineLatest(
            ThrowingFlow(of: 2),
            ThrowingFlow(of: 3),
            ThrowingFlow(of: 4),
            ThrowingFlow(of: 5)
        )
        try await ProbeScope.run { scope in
            let tester = scope.probe(combined.map { [$0.0, $0.1, $0.2, $0.3, $0.4] })
            try await tester.expectValue([1, 2, 3, 4, 5])
        }
    }

    @Test("ThrowingFlow six-way combineLatest propagates an error from any source")
    func throwingSixWayError() async throws {
        struct Bad: Error, Equatable {}
        let failing = ThrowingFlow<Int> { _ in throw Bad() }
        let first: ThrowingFlow<Int> = ThrowingFlow(of: 1)
        let second: ThrowingFlow<Int> = ThrowingFlow(of: 2)
        let third: ThrowingFlow<Int> = ThrowingFlow(of: 3)
        let fourth: ThrowingFlow<Int> = ThrowingFlow(of: 4)
        let fifth: ThrowingFlow<Int> = ThrowingFlow(of: 5)
        let combined: ThrowingFlow<Int> = first.combineLatest(second, third, fourth, fifth, failing) {
            (a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) in a + b + c + d + e + f
        }
        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            try await tester.expectError(Bad())
        }
    }

    @Test("ThrowingFlow six-way combineLatest combines when all sources emit")
    func throwingSixWayLatest() async throws {
        let first: ThrowingFlow<Int> = ThrowingFlow(of: 1)
        let second: ThrowingFlow<Int> = ThrowingFlow(of: 2)
        let third: ThrowingFlow<Int> = ThrowingFlow(of: 4)
        let fourth: ThrowingFlow<Int> = ThrowingFlow(of: 8)
        let fifth: ThrowingFlow<Int> = ThrowingFlow(of: 16)
        let sixth: ThrowingFlow<Int> = ThrowingFlow(of: 32)
        let combined: ThrowingFlow<Int> = first.combineLatest(second, third, fourth, fifth, sixth) {
            (a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) in a + b + c + d + e + f
        }
        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            try await tester.expectValue(63)
        }
    }
}

private struct CombineArrayBoom: Error, Equatable {
    let code: Int
}

private struct CombineArraySplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("combineLatest array overload", .timeLimit(.minutes(1)))
struct CombineLatestArrayTests {
    @Test("Flow.combineLatest([]) completes immediately without emitting")
    func emptyArrayCompletes() async {
        let result = await Flow<[Int]>.combineLatest([]).toArray()
        #expect(result.isEmpty)
    }

    @Test("Flow.combineLatest combines more than six flows in index order")
    func combinesEightFlowsInOrder() async throws {
        let sources = (0..<8).map { _ in MutableSharedFlow<Int>(replay: 0) }
        let combined: Flow<[Int]> = Flow.combineLatest(sources.map { $0.asFlow() })

        try await ProbeScope.run { scope in
            let tester = scope.probe(combined)
            for source in sources {
                try #require(
                    await waitReturns { try await source.waitForSubscribers(1) },
                    "source never subscribed"
                )
            }

            // First seven emit: still waiting on the eighth.
            for idx in 0..<7 {
                await sources[idx].emit(idx + 1)
            }
            await sources[7].emit(8)
            try #require(
                await waitReturns { try await tester.expectValue([1, 2, 3, 4, 5, 6, 7, 8]) },
                "initial combined array never arrived"
            )

            // Updating one slot re-emits with latest values of all eight.
            await sources[3].emit(40)
            try #require(
                await waitReturns { try await tester.expectValue([1, 2, 3, 40, 5, 6, 7, 8]) },
                "updated combined array never arrived"
            )
        }
    }

    @Test("Flow.combineLatest with transform maps each latest snapshot")
    func flowArrayTransform() async {
        let flows = (1...7).map { Flow(of: $0) }
        let sums = await Flow.combineLatest(flows) { values in
            values.reduce(0, +)
        }.toArray()
        #expect(sums == [28])
    }

    @Test("Flow.combineLatest cancels open siblings when one input completes empty")
    func emptyInputCancelsOpenSiblings() async throws {
        let openCancelled = Signal()
        let openFlow = Flow<Int> { _ in
            await parkUntilCancelled()
            if Task.isCancelled { openCancelled.fire() }
        }
        let combined = Flow.combineLatest([Flow<Int>.empty, openFlow])
        let task = Task { await combined.toArray() }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "combineLatest hung when an input completed empty")
        #expect(await task.value.isEmpty)
        try #require(await openCancelled.fires(safetyNet: .seconds(5)), "open sibling was never cancelled")
    }

    @Test("ThrowingFlow.combineLatest([]) completes without error")
    func throwingEmptyArrayCompletes() async throws {
        let received = Recorder<[Int]>()
        try await ThrowingFlow<[Int]>.combineLatest([]).collect { received.record($0) }
        #expect(received.elements.isEmpty)
    }

    @Test("ThrowingFlow.combineLatest combines seven flows and applies transform")
    func throwingSevenFlowsWithTransform() async throws {
        let flows = (1...7).map { ThrowingFlow(of: $0) }
        let received = Recorder<Int>()
        try await ThrowingFlow.combineLatest(flows) { values in
            values.reduce(0, +)
        }.collect { received.record($0) }
        #expect(received.elements == [28])
    }

    @Test("ThrowingFlow.combineLatest rethrows input error immediately and cancels open siblings")
    func throwingInputErrorCancelsOpenSibling() async throws {
        let openCancelled = Signal()
        let openFlow = ThrowingFlow<Int> { _ in
            await parkUntilCancelled()
            if Task.isCancelled { openCancelled.fire() }
        }
        let failingFlow = ThrowingFlow<Int> { _ in
            throw CombineArrayBoom(code: 1)
        }
        let task = Task {
            try await ThrowingFlow.combineLatest([openFlow, failingFlow]).collect { _ in }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "input error was held by open sibling")
        await #expect(throws: CombineArrayBoom(code: 1)) { try await task.value }
        try #require(await openCancelled.fires(safetyNet: .seconds(5)), "open sibling was never cancelled")
    }

    @Test("ThrowingFlow.combineLatest rethrows downstream error immediately and cancels open inputs")
    func throwingDownstreamErrorCancelsInputs() async throws {
        let cancelled = Signal()
        let openFlow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
            if Task.isCancelled { cancelled.fire() }
        }
        let task = Task {
            try await ThrowingFlow.combineLatest([openFlow, ThrowingFlow(of: 2)]).collect { _ in
                throw CombineArrayBoom(code: 2)
            }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "downstream error was held by open input")
        await #expect(throws: CombineArrayBoom(code: 2)) { try await task.value }
        try #require(await cancelled.fires(safetyNet: .seconds(5)), "open input was never cancelled")
    }

    @Test("Seeded fuzz: combineLatest array produces snapshots matching input count and final values")
    func seededFuzzArrayCombine() async throws {
        let seed: UInt64 = 20_261_217
        print("CombineLatestArrayTests fuzz seed: \(seed)")
        var rng = CombineArraySplitMix64(state: seed)

        for round in 0..<60 {
            let flowCount = Int.random(in: 1...10, using: &rng)
            var sequences: [[Int]] = []
            for _ in 0..<flowCount {
                let len = Int.random(in: 1...5, using: &rng)
                var seq: [Int] = []
                for step in 0..<len {
                    seq.append(step * 10 + Int.random(in: 0...9, using: &rng))
                }
                sequences.append(seq)
            }

            let flows = sequences.map { seq in Flow(seq) }
            let snapshots = await Flow.combineLatest(flows).toArray()
            #expect(!snapshots.isEmpty, "round \(round), seed \(seed)")
            for snap in snapshots {
                #expect(snap.count == flowCount, "wrong width round \(round), seed \(seed)")
            }
            let expectedFinal = sequences.compactMap(\.last)
            #expect(snapshots.last == expectedFinal, "final snapshot mismatch round \(round), seed \(seed)")
        }
    }
}
