import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowHotStreams

@Suite("Flow.asStateFlow")
struct AsStateFlowTests {
    @Test("asStateFlow exposes initial value before upstream emits")
    func initialValueVisible() async throws {
        let sawInitial = Signal()
        let upstream = Flow<Int> { collector in
            // Held back until the test has read the initial value.
            await sawInitial.wait()
            await collector.emit(42)
        }

        let stateFlow = upstream.asStateFlow(
            initialValue: 0,
            strategy: .lazy
        )

        try await stateFlow.asFlow().probing { tester in
            try await tester.expectValue(0)
            sawInitial.fire()
            try await tester.expectValue(42)
        }
    }

    @Test("asStateFlow with .eager starts upstream immediately")
    func eagerStartsUpstream() async throws {
        let upstream = Flow<String> { collector in
            await collector.emit("eager-emit")
        }
        let stateFlow = upstream.asStateFlow(
            initialValue: "initial",
            strategy: .eager
        )

        // Either the initial value then the emission, or the emission alone
        // when it landed before the subscription: never more than two reads.
        try await stateFlow.asFlow().probing { reader in
            var latest = try await reader.awaitValue()
            if latest != "eager-emit" { latest = try await reader.awaitValue() }
            #expect(latest == "eager-emit")
        }
        #expect(stateFlow.value == "eager-emit")
    }
}

private struct NonEquatableSnapshot: Sendable {
    let id: Int
    let label: String
}

private struct StateFlowSplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("Non-Equatable StateFlow support", .timeLimit(.minutes(1)))
struct NonEquatableStateFlowTests {
    @Test("MutableStateFlow accepts non-Equatable elements and emits every update")
    func mutableStateFlowNonEquatable() async throws {
        let state = MutableStateFlow(NonEquatableSnapshot(id: 1, label: "a"))
        #expect(state.value.id == 1)

        let received = Recorder<Int>()
        let task = Task {
            await state.asFlow().collect { received.record($0.id) }
        }
        defer { task.cancel() }

        try #require(await received.records(atLeast: 1, safetyNet: .seconds(5)), "initial snapshot never emitted")
        state.send(NonEquatableSnapshot(id: 1, label: "a-again"))
        state.send(NonEquatableSnapshot(id: 2, label: "b"))
        try #require(await received.records(atLeast: 3, safetyNet: .seconds(5)), "non-Equatable updates were dropped")
        #expect(received.elements == [1, 1, 2])

        let prev = state.getAndUpdate { NonEquatableSnapshot(id: $0.id + 10, label: "updated") }
        #expect(prev.id == 2)
        #expect(state.value.id == 12)
        let readOnly: any StateFlow<NonEquatableSnapshot> = state.asStateFlow()
        #expect(readOnly.value.id == 12)
    }

    @Test("MutableStateFlow accepts custom isEquivalent for non-Equatable deduplication")
    func mutableStateFlowCustomEquivalence() async throws {
        let state = MutableStateFlow(
            NonEquatableSnapshot(id: 1, label: "first"),
            isEquivalent: { $0.id == $1.id }
        )

        let received = Recorder<String>()
        let task = Task {
            await state.asFlow().collect { received.record($0.label) }
        }
        defer { task.cancel() }

        try #require(await received.records(atLeast: 1, safetyNet: .seconds(5)), "initial value never emitted")
        state.send(NonEquatableSnapshot(id: 1, label: "duplicate-id"))
        state.send(NonEquatableSnapshot(id: 2, label: "second"))
        try #require(await received.records(atLeast: 2, safetyNet: .seconds(5)), "distinct snapshot never emitted")
        state.close()
        try #require(await task.returns(safetyNet: .seconds(5)), "closed state flow never ended")
        #expect(received.elements == ["first", "second"])
    }

    @Test("Equatable MutableStateFlow still deduplicates automatically with ==")
    func equatableStillDeduplicates() async throws {
        let state = MutableStateFlow(1)
        let received = Recorder<Int>()
        let task = Task {
            await state.asFlow().collect { received.record($0) }
        }
        defer { task.cancel() }

        try #require(await received.records(atLeast: 1, safetyNet: .seconds(5)), "initial value never emitted")
        state.send(1)
        state.send(1)
        state.send(2)
        try #require(await received.records(atLeast: 2, safetyNet: .seconds(5)), "distinct value never emitted")
        state.close()
        try #require(await task.returns(safetyNet: .seconds(5)), "closed state flow never ended")
        #expect(received.elements == [1, 2])
    }

    @Test("Flow.asStateFlow works with non-Equatable elements and optional isEquivalent")
    func flowAsStateFlowNonEquatable() async throws {
        let upstream = Flow(of:
            NonEquatableSnapshot(id: 1, label: "dup"),
            NonEquatableSnapshot(id: 2, label: "next")
        )
        let stateFlow: any StateFlow<NonEquatableSnapshot> = upstream.asStateFlow(
            initialValue: NonEquatableSnapshot(id: 1, label: "init"),
            strategy: .lazy,
            isEquivalent: { $0.id == $1.id }
        )

        let received = Recorder<String>()
        let task = Task {
            await stateFlow.asFlow().collect { received.record($0.label) }
        }
        defer { task.cancel() }

        try #require(await received.records(atLeast: 2, safetyNet: .seconds(5)), "asStateFlow never delivered distinct snapshot")
        #expect(received.elements == ["init", "next"])
    }

    @Test("Seeded fuzz: custom equivalence deduplicates consecutive equivalent non-Equatable values")
    func seededFuzzNonEquatableEquivalence() async throws {
        let seed: UInt64 = 20_261_221
        print("NonEquatableStateFlowTests fuzz seed: \(seed)")
        var rng = StateFlowSplitMix64(state: seed)

        for round in 0..<40 {
            let count = Int.random(in: 1...25, using: &rng)
            var ids: [Int] = []
            for _ in 0..<count {
                ids.append(Int.random(in: 0...4, using: &rng))
            }
            let state = MutableStateFlow(
                NonEquatableSnapshot(id: ids[0], label: "0"),
                isEquivalent: { $0.id == $1.id }
            )
            let incoming = state.subscribed()
            for (idx, id) in ids.dropFirst().enumerated() {
                state.send(NonEquatableSnapshot(id: id, label: "\(idx + 1)"))
            }
            state.close()

            let got = Recorder<Int>()
            await incoming.collect { got.record($0.id) }

            var expected: [Int] = []
            for id in ids {
                if expected.last != id { expected.append(id) }
            }
            #expect(got.elements == expected, "round \(round), seed \(seed)")
        }
    }
}
