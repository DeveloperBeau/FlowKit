import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowHotStreams

/// The subscriber waiters of a type-erased shared flow built by `asSharedFlow`.
private func waiting<Element: Sendable>(_ flow: any SharedFlow<Element>) -> any SubscriberCountWaiting {
    guard let waiting = flow as? any SubscriberCountWaiting else {
        preconditionFailure("\(type(of: flow)) does not wait on subscribers")
    }
    return waiting
}

@Suite("Flow.asSharedFlow")
struct AsSharedFlowTests {
    @Test("asSharedFlow broadcasts upstream values to subscribers")
    func broadcasts() async throws {
        let subscribed = Signal()
        let upstream = Flow<String> { collector in
            // Held back until the subscriber is registered; replay is 0.
            await subscribed.wait()
            await collector.emit("first")
            await collector.emit("second")
        }

        let shared = upstream.asSharedFlow(
            replay: 0,
            strategy: .lazy
        )

        try await shared.asFlow().probing { tester in
            try await waiting(shared).waitForSubscribers(1)
            subscribed.fire()
            try await tester.expectValue("first")
            try await tester.expectValue("second")
        }
    }
}

private struct SharingBoom: Error, Equatable {
    let code: Int
}

private struct NonEquatableSharedState: Sendable {
    let version: Int
}

private struct ThrowingSharingSplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("ThrowingFlow.asSharedFlow and asStateFlow", .timeLimit(.minutes(1)))
struct ThrowingFlowSharingTests {
    @Test("ThrowingFlow.asSharedFlow broadcasts values and rethrows upstream failure to current and future collectors")
    func sharedFlowBroadcastsAndRethrowsFailure() async throws {
        let release = Signal()
        let starts = Mutex(0)
        let upstream = ThrowingFlow<Int> { collector in
            starts.withLock { $0 += 1 }
            await release.wait()
            try await collector.emit(1)
            try await collector.emit(2)
            throw SharingBoom(code: 1)
        }

        let shared: any ThrowingSharedFlow<Int> = upstream.asSharedFlow(replay: 0, strategy: .lazy)
        let waitingShared = try #require(shared as? any SubscriberCountWaiting)

        let gotA = Recorder<Int>()
        let gotB = Recorder<Int>()
        let taskA = Task { try await shared.asThrowingFlow().collect { gotA.record($0) } }
        let taskB = Task { try await shared.asThrowingFlow().collect { gotB.record($0) } }
        defer {
            release.fire()
            taskA.cancel()
            taskB.cancel()
        }

        try #require(
            await waitReturns { try await waitingShared.waitForSubscribers(2) },
            "both subscribers never attached"
        )
        release.fire()

        try #require(await taskA.returns(safetyNet: .seconds(5)), "collector A never terminated")
        try #require(await taskB.returns(safetyNet: .seconds(5)), "collector B never terminated")
        await #expect(throws: SharingBoom(code: 1)) { try await taskA.value }
        await #expect(throws: SharingBoom(code: 1)) { try await taskB.value }
        #expect(gotA.elements == [1, 2])
        #expect(gotB.elements == [1, 2])

        // A future collector gets the same failure immediately without restarting upstream.
        await #expect(throws: SharingBoom(code: 1)) {
            try await shared.asThrowingFlow().collect { _ in }
        }
        #expect(starts.withLock { $0 } == 1)
    }

    @Test("ThrowingFlow.asSharedFlow works cleanly when upstream completes normally")
    func sharedFlowHappyPath() async throws {
        let upstream = ThrowingFlow<Int>(of: 10, 20)
        let shared = upstream.asSharedFlow(replay: 2, strategy: .eager)
        let got = Recorder<Int>()
        let task = Task { try await shared.asThrowingFlow().collect { got.record($0) } }
        defer { task.cancel() }

        try #require(await got.records(atLeast: 2, safetyNet: .seconds(5)), "replayed values never arrived")
        #expect(got.elements == [10, 20])
    }

    @Test("ThrowingFlow.asStateFlow delivers updates and rethrows upstream failure to current and future collectors")
    func stateFlowDeliversUpdatesAndFailure() async throws {
        let release = Signal()
        let starts = Mutex(0)
        let upstream = ThrowingFlow<Int> { collector in
            starts.withLock { $0 += 1 }
            await release.wait()
            try await collector.emit(1)
            try await collector.emit(1)
            try await collector.emit(2)
            throw SharingBoom(code: 2)
        }

        let stateFlow: any ThrowingStateFlow<Int> = upstream.asStateFlow(initialValue: 0, strategy: .lazy)
        #expect(stateFlow.value == 0)

        let got = Recorder<Int>()
        let task = Task {
            try await stateFlow.asThrowingFlow().collect { got.record($0) }
        }
        defer {
            release.fire()
            task.cancel()
        }

        try #require(await got.records(atLeast: 1, safetyNet: .seconds(5)), "initial state never arrived")
        release.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "state collector never terminated on failure")
        await #expect(throws: SharingBoom(code: 2)) { try await task.value }
        #expect(got.elements == [0, 1, 2])
        #expect(stateFlow.value == 2)

        // A future collector immediately receives the same error and does not restart upstream.
        await #expect(throws: SharingBoom(code: 2)) {
            try await stateFlow.asThrowingFlow().collect { _ in }
        }
        #expect(starts.withLock { $0 } == 1)
    }

    @Test("ThrowingFlow.asStateFlow supports non-Equatable elements")
    func stateFlowNonEquatable() async throws {
        let upstream = ThrowingFlow<NonEquatableSharedState> { collector in
            try await collector.emit(NonEquatableSharedState(version: 2))
            throw SharingBoom(code: 3)
        }
        let stateFlow = upstream.asStateFlow(
            initialValue: NonEquatableSharedState(version: 1),
            strategy: .lazy
        )
        let got = Recorder<Int>()
        await #expect(throws: SharingBoom(code: 3)) {
            try await stateFlow.asThrowingFlow().collect { got.record($0.version) }
        }
        #expect(got.elements.contains(1) || got.elements.contains(2))
        #expect(stateFlow.value.version == 2)
    }

    @Test("Seeded fuzz: ThrowingFlow.asSharedFlow delivers all pre-failure values and rethrows the error")
    func seededFuzzThrowingSharedFlow() async throws {
        let seed: UInt64 = 20_261_223
        print("ThrowingFlowSharingTests fuzz seed: \(seed)")
        var rng = ThrowingSharingSplitMix64(state: seed)

        for round in 0..<30 {
            let count = Int.random(in: 0...10, using: &rng)
            let values = Array(0..<count)
            let release = Signal()
            let upstream = ThrowingFlow<Int> { collector in
                await release.wait()
                for v in values {
                    try await collector.emit(v)
                }
                throw SharingBoom(code: round)
            }
            let shared = upstream.asSharedFlow(replay: 0, strategy: .lazy)
            let waitingShared = try #require(shared as? any SubscriberCountWaiting)
            let got = Recorder<Int>()
            let task = Task { try await shared.asThrowingFlow().collect { got.record($0) } }
            defer {
                release.fire()
                task.cancel()
            }
            try #require(
                await waitReturns { try await waitingShared.waitForSubscribers(1) },
                "subscriber never attached round \(round), seed \(seed)"
            )
            release.fire()
            try #require(await task.returns(safetyNet: .seconds(5)), "collector hung round \(round), seed \(seed)")
            await #expect(throws: SharingBoom(code: round), "round \(round), seed \(seed)") {
                try await task.value
            }
            #expect(got.elements == values, "round \(round), seed \(seed)")
        }
    }
}
