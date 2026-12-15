import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowHotStreams

@Suite("Read-only hot stream views")
struct ReadOnlyViewTests {
    // MARK: - asStateFlow()

    @Test("state view reflects every send, including replay to late subscribers")
    func stateViewReflectsSends() async throws {
        let source = MutableStateFlow(0)
        let view = source.asStateFlow()

        #expect(view.value == 0)

        source.send(1)
        #expect(view.value == 1)

        // A late subscriber on the view replays the current value.
        try await view.asFlow().probing { tester in
            try await tester.expectValue(1)
            source.send(2)
            try await tester.expectValue(2)
        }
        #expect(view.value == 2)
    }

    @Test("state view cannot be cast back to its mutable source")
    func stateViewHidesMutation() async {
        let source = MutableStateFlow(0)
        let view = source.asStateFlow()
        // The compile-time surface (`any StateFlow`) has no send/update; the
        // wrapper also blocks recovering the mutable type at runtime.
        #expect(!(view is MutableStateFlow<Int>))
    }

    @Test("state view subscribers converge on the final value under a send storm")
    func stateViewSendStorm() async throws {
        let source = MutableStateFlow(0)
        let view = source.asStateFlow()

        let latestA = Recorder<Int>()
        let latestB = Recorder<Int>()
        let subscriberA = Task {
            await view.asFlow().collect { value in latestA.record(value) }
        }
        let subscriberB = Task {
            await view.asFlow().collect { value in latestB.record(value) }
        }
        // Both subscribers observe the seed before the storm so neither races
        // its own subscription against the sends.
        try #require(await latestA.records(atLeast: 1, safetyNet: .seconds(5)), "subscriber A never observed the seed value")
        try #require(await latestB.records(atLeast: 1, safetyNet: .seconds(5)), "subscriber B never observed the seed value")

        await withTaskGroup(of: Void.self) { group in
            for value in 1...100 {
                group.addTask { source.send(value) }
            }
        }
        // Deterministic final value after the storm quiesces.
        source.send(-1)

        try #require(await latestA.records(safetyNet: .seconds(5)) { $0.last == -1 }, "subscriber A never converged on -1")
        try #require(await latestB.records(safetyNet: .seconds(5)) { $0.last == -1 }, "subscriber B never converged on -1")
        #expect(latestA.last == -1)
        #expect(latestB.last == -1)
        #expect(view.value == -1)

        subscriberA.cancel()
        subscriberB.cancel()
    }

    // MARK: - asSharedFlow()

    @Test("shared view forwards emissions and replay to subscribers")
    func sharedViewForwardsEmissions() async throws {
        let source = MutableSharedFlow<String>(replay: 1)
        await source.emit("replayed")
        let view = source.asSharedFlow()

        try await view.asFlow().probing { tester in
            try await tester.expectValue("replayed")
            await source.emit("live")
            try await tester.expectValue("live")
        }
    }

    @Test("shared view exposes the source's subscription count")
    func sharedViewSubscriptionCount() async throws {
        let source = MutableSharedFlow<Int>()
        let view = source.asSharedFlow()
        #expect(await view.subscriptionCount == 0)

        let subscriber = Task {
            await view.asFlow().collect { _ in }
        }
        try await source.waitForSubscribers(1)
        #expect(await view.subscriptionCount == 1)
        #expect(await source.subscriptionCount == 1)

        subscriber.cancel()
        try await source.waitForSubscribers(atMost: 0)
        #expect(await view.subscriptionCount == 0)
    }

    @Test("shared view cannot be cast back to its mutable source")
    func sharedViewHidesMutation() async {
        let source = MutableSharedFlow<Int>()
        let view = source.asSharedFlow()
        #expect(!(view is MutableSharedFlow<Int>))
    }
}
