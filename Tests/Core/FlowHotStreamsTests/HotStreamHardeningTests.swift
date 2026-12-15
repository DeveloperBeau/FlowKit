import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowHotStreams

@Suite("Hot stream hardening")
struct HotStreamHardeningTests {
    // MARK: - Sharing: one upstream for many collectors

    @Test("A shared cold upstream runs once and is multicast, not once per collector")
    func sharedUpstreamStartsOnce() async throws {
        let starts = Mutex(0)
        // Finite source: emits once and completes, so nothing leaks. The
        // second collector still gets the value from the replay cache.
        let source = Flow<Int> { collector in
            starts.withLock { $0 += 1 }
            await collector.emit(1)
        }
        let shared = source.asSharedFlow(replay: 1)

        let aGot = Signal()
        let bGot = Signal()
        let a = Task { await shared.asFlow().collect { _ in aGot.fire() } }
        let b = Task { await shared.asFlow().collect { _ in bGot.fire() } }

        try #require(await aGot.fires(safetyNet: .seconds(5)), "collector A never received a value")
        try #require(await bGot.fires(safetyNet: .seconds(5)), "collector B never received a value")
        #expect(starts.withLock { $0 } == 1, "the cold upstream must run once and multicast, not once per collector")

        a.cancel()
        b.cancel()
        await a.value
        await b.value
    }

    // MARK: - StateFlow under concurrent writers

    @Test("StateFlow serializes concurrent writes and never loses the final value")
    func stateFlowConcurrentWritesConverge() async throws {
        let sentinel = 999_999
        let state = MutableStateFlow(-1)
        let observed = Recorder<Int>()
        let collecting = Task {
            await state.asFlow().collect { value in observed.record(value) }
        }

        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                group.addTask {
                    for step in 0..<100 { state.send(writer * 1000 + step) }
                }
            }
            await group.waitForAll()
        }
        // The last write wins because the actor serializes sends.
        state.send(sentinel)

        try #require(
            await observed.records(safetyNet: .seconds(5)) { $0.last == sentinel },
            "StateFlow collector never observed the final sentinel value"
        )
        #expect(state.value == sentinel, "the final write must survive 800 concurrent writes")

        #expect(observed.last == sentinel)

        collecting.cancel()
        await collecting.value
    }

    // MARK: - SharedFlow replay ring-buffer overflow

    @Test("SharedFlow replays only the last N values when more than N were emitted")
    func sharedFlowReplayKeepsLastN() async throws {
        let shared = MutableSharedFlow<Int>(replay: 3)
        for value in 1...5 { await shared.emit(value) }

        let received = Recorder<Int>()
        let collecting = Task {
            await shared.asFlow().collect { value in received.record(value) }
        }
        try #require(await received.records(atLeast: 3, safetyNet: .seconds(5)), "late subscriber never received 3 replayed values")

        #expect(received.elements == [3, 4, 5], "a late subscriber gets exactly the last 3 of 5 emitted")

        collecting.cancel()
        await collecting.value
    }
}
