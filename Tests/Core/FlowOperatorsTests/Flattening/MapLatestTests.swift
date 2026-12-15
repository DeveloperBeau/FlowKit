import Testing
import FlowCore
import FlowSharedModels
import FlowHotStreams
import FlowTesting
import FlowTestSupport
import FlowOperators

@Suite("mapLatest / transformLatest")
struct MapLatestTests {
    @Test("mapLatest cancels the in-flight transform when a newer value arrives")
    func cancelsStaleTransform() async throws {
        let upstream = MutableSharedFlow<Int>(replay: 0)
        let firstStarted = Signal()
        let firstCancelled = Signal()

        let results = upstream.asFlow().mapLatest { value -> String in
            if value == 1 {
                firstStarted.fire()
                // Park until cancelled; only cancellation can end this work.
                await parkUntilCancelled()
                firstCancelled.fire()
            }
            return "done-\(value)"
        }

        try await ProbeScope.run { scope in
            let tester = scope.probe(results)
            try await upstream.waitForSubscribers(1)

            await upstream.emit(1)
            try #require(await firstStarted.fires(safetyNet: .seconds(5)), "first mapLatest transform never started")
            await upstream.emit(2)

            try await tester.expectValue("done-2")
            try #require(await firstCancelled.fires(safetyNet: .seconds(5)), "first mapLatest transform was never cancelled")
            #expect(firstCancelled.hasFired)
        }
    }

    @Test("mapLatest maps every value when the upstream is paced by delivery")
    func sequentialUpstreamMapsAll() async {
        // The upstream emits the next value only after the previous result
        // was observed, so no transform is ever superseded. A free-running
        // upstream may legitimately skip intermediate results (Kotlin
        // mapLatest semantics), which under load made a plain
        // Flow(of: 1, 2, 3) version of this test flaky.
        let observed = Recorder<Int>()
        let upstream = Flow<Int> { collector in
            for value in 1...3 {
                await collector.emit(value)
                #expect(await observed.records(atLeast: value, safetyNet: .seconds(5)), "downstream never observed mapped value \(value)")
            }
        }
        await upstream.mapLatest { $0 * 10 }.collect { value in
            observed.record(value)
        }
        #expect(observed.elements == [10, 20, 30])
    }

    @Test("transformLatest can emit multiple values per upstream value")
    func transformEmitsMultiple() async {
        let result = await Flow(of: 1).transformLatest { value, collector in
            await collector.emit("\(value)-a")
            await collector.emit("\(value)-b")
        }.toArray()
        #expect(result == ["1-a", "1-b"])
    }

    @Test("ThrowingFlow.mapLatest propagates a transform error")
    func throwingTransformPropagates() async throws {
        struct Bad: Error, Equatable {}
        let flow = ThrowingFlow(of: 1).mapLatest { _ -> Int in throw Bad() }
        try await ProbeScope.run { scope in
            let tester = scope.probe(flow)
            try await tester.expectError(Bad())
        }
    }
}
