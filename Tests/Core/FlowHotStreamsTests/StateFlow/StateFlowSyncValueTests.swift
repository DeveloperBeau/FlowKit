import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowHotStreams

/// A value written by one identified writer; used to check that concurrent
/// writers never produce torn or out-of-program-order observations.
private struct WriterStamp: Sendable, Equatable {
    let writer: Int
    let iteration: Int
}

@Suite("MutableStateFlow synchronous value")
struct StateFlowSyncValueTests {
    // MARK: - Success

    @Test("synchronous set followed by synchronous get returns the value")
    func syncSetThenGet() {
        let state = MutableStateFlow(0)
        state.value = 42
        #expect(state.value == 42)

        state.send(7)
        #expect(state.value == 7)

        state.update { $0 * 2 }
        #expect(state.value == 14)
    }

    @Test("collectors observe values set synchronously, ending with the latest")
    func collectorsSeeLatest() async throws {
        let state = MutableStateFlow(0)
        try await state.asFlow().probing { tester in
            try await tester.expectValue(0)
            state.value = 1
            try await tester.expectValue(1)
            state.value = 2
            try await tester.expectValue(2)
        }
        #expect(state.value == 2)
    }

    @Test("setting an equal value is a no-op (deduplication preserved)")
    func equalSetIsNoOp() async throws {
        let state = MutableStateFlow(5)
        try await state.asFlow().probing { tester in
            try await tester.expectValue(5)
            state.value = 5
            // The duplicate must not arrive ahead of the next distinct value.
            state.value = 6
            try await tester.expectNextValue(6)
        }
    }

    @Test("synchronous atomics: getAndUpdate, updateAndGet, compareAndSet")
    func syncAtomics() {
        let state = MutableStateFlow(10)
        #expect(state.getAndUpdate { $0 + 1 } == 10)
        #expect(state.value == 11)
        #expect(state.updateAndGet { $0 + 1 } == 12)
        #expect(state.compareAndSet(expected: 12, newValue: 20))
        #expect(!state.compareAndSet(expected: 12, newValue: 30))
        #expect(state.value == 20)
    }

    // MARK: - Misuse

    @Test("setting the value from inside a collector callback does not deadlock")
    func setFromCollectorCallbackDoesNotDeadlock() async throws {
        let state = MutableStateFlow(0)
        let observed = Recorder<Int>()

        let collector = Task {
            await state.asFlow().collect { value in
                observed.record(value)
                if value == 1 {
                    // A synchronous re-entrant set while the delivery that
                    // carried `1` is still being processed.
                    state.value = 2
                }
            }
        }

        // Only set after the collector has replayed the initial value, so the
        // observed sequence is fully determined.
        try #require(await observed.records(atLeast: 1, safetyNet: .seconds(5)), "collector never observed initial value")
        state.value = 1
        try #require(
            await observed.records(safetyNet: .seconds(5)) { $0.contains(2) },
            "collector never observed re-entrant value 2"
        )
        #expect(observed.elements == [0, 1, 2], "the re-entrant set is delivered after the current one")
        #expect(state.value == 2)
        collector.cancel()
    }

    // MARK: - Fuzz / adversarial

    @Test("multi-thread set storm: no torn reads, per-writer monotonic order, convergence")
    func multiThreadSetStorm() async throws {
        let writers = 8
        let iterations = 200
        let initial = WriterStamp(writer: -1, iteration: 0)
        let state = MutableStateFlow(initial)

        let observed = Recorder<WriterStamp>()
        let collector = Task {
            await state.asFlow().collect { value in
                observed.record(value)
            }
        }
        try #require(await observed.records(atLeast: 1, safetyNet: .seconds(5)), "collector never observed initial stamp")

        // Concurrent writers hammer the value from multiple threads; reader
        // tasks pull the sync getter the whole time.
        let readerSawInvalid = Mutex(false)
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<writers {
                group.addTask {
                    for iteration in 1...iterations {
                        state.value = WriterStamp(writer: writer, iteration: iteration)
                    }
                }
            }
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<500 {
                        let snapshot = state.value
                        let valid = snapshot == initial
                            || ((0..<writers).contains(snapshot.writer)
                                && (1...iterations).contains(snapshot.iteration))
                        if !valid { readerSawInvalid.withLock { $0 = true } }
                        await Task.yield()
                    }
                }
            }
        }
        #expect(!readerSawInvalid.withLock { $0 }, "a synchronous get must never observe a torn value")

        // Deterministic convergence point after the storm.
        let final = WriterStamp(writer: 99, iteration: 1)
        state.value = final
        try #require(
            await observed.records(safetyNet: .seconds(5)) { $0.last == final },
            "collector never converged on final stamp"
        )
        #expect(state.value == final)
        #expect(observed.elements.last == final, "collectors converge on the final value")

        // Program order per writer: for any single writer, observed
        // iterations must strictly increase (conflation may skip, never
        // reorder or repeat).
        let sequence = observed.elements
        for writer in 0..<writers {
            let iterationsSeen = sequence.filter { $0.writer == writer }.map(\.iteration)
            let monotonic = zip(iterationsSeen, iterationsSeen.dropFirst()).allSatisfy { $0 < $1 }
            #expect(monotonic, "writer \(writer)'s observed values must follow its program order")
        }

        collector.cancel()
    }
}
