import Testing
import FlowCore
import FlowTesting
import FlowTestSupport
import FlowSharedModels
@testable import FlowOperators
import Dispatch

@Suite("ThrowingFlow operators")
struct ThrowingFlowOperatorTests {
    // MARK: - Transform operators

    @Test("ThrowingFlow.map transforms each value")
    func map() async throws {
        let flow = ThrowingFlow(of: 1, 2, 3)
        try await flow.map { $0 * 10 }.probing { tester in
            try await tester.expectValue(10)
            try await tester.expectValue(20)
            try await tester.expectValue(30)
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.map propagates errors from transform")
    func mapError() async throws {
        struct ParseError: Error, Equatable {}
        let flow = ThrowingFlow(of: "1", "bad", "3")
        try await flow.map { s -> Int in
            guard let i = Int(s) else { throw ParseError() }
            return i
        }.probing { tester in
            try await tester.expectValue(1)
            try await tester.expectError(ParseError())
        }
    }

    @Test("ThrowingFlow.compactMap drops nil values")
    func compactMap() async throws {
        let flow = ThrowingFlow(of: "1", "two", "3")
        try await flow.compactMap { Int($0) }.probing { tester in
            try await tester.expectValue(1)
            try await tester.expectValue(3)
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.filter emits only matching values")
    func filter() async throws {
        let flow = ThrowingFlow(of: 1, 2, 3, 4, 5, 6)
        try await flow.filter { $0.isMultiple(of: 2) }.probing { tester in
            try await tester.expectValue(2)
            try await tester.expectValue(4)
            try await tester.expectValue(6)
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.transform can fan out")
    func transform() async throws {
        let flow = ThrowingFlow(of: 1, 2)
        try await flow.transform { value, collector in
            try await collector.emit("\(value)a")
            try await collector.emit("\(value)b")
        }.probing { tester in
            try await tester.expectValue("1a")
            try await tester.expectValue("1b")
            try await tester.expectValue("2a")
            try await tester.expectValue("2b")
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.prefix takes first N")
    func prefix() async throws {
        let flow = ThrowingFlow(of: 1, 2, 3, 4, 5)
        try await flow.prefix(2).probing { tester in
            try await tester.expectValue(1)
            try await tester.expectValue(2)
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.dropFirst skips first N")
    func dropFirst() async throws {
        let flow = ThrowingFlow(of: 1, 2, 3, 4, 5)
        try await flow.dropFirst(3).probing { tester in
            try await tester.expectValue(4)
            try await tester.expectValue(5)
            try await tester.expectCompletion()
        }
    }

    @Test("ThrowingFlow.scan accumulates")
    func scan() async throws {
        let flow = ThrowingFlow(of: 1, 2, 3)
        try await flow.scan(0) { $0 + $1 }.probing { tester in
            try await tester.expectValue(1)
            try await tester.expectValue(3)
            try await tester.expectValue(6)
            try await tester.expectCompletion()
        }
    }

    // MARK: - Lifecycle operators

    @Test("ThrowingFlow.onStart runs before upstream")
    func onStart() async throws {
        let log = Mutex<[String]>([])
        let flow = ThrowingFlow<Int> { collector in
            log.withLock { $0.append("upstream") }
            try await collector.emit(1)
        }
        try await flow.onStart {
            log.withLock { $0.append("onStart") }
        }.probing { tester in
            try await tester.expectValue(1)
            try await tester.expectCompletion()
        }
        #expect(log.withLock { $0 } == ["onStart", "upstream"])
    }

    @Test("ThrowingFlow.onEach runs side-effect")
    func onEach() async throws {
        let observed = Mutex<[Int]>([])
        let flow = ThrowingFlow(of: 10, 20)
        try await flow.onEach { value in
            observed.withLock { $0.append(value) }
        }.probing { tester in
            try await tester.expectValue(10)
            try await tester.expectValue(20)
            try await tester.expectCompletion()
        }
        #expect(observed.withLock { $0 } == [10, 20])
    }

    @Test("ThrowingFlow.onCompletion receives nil on success")
    func onCompletionSuccess() async throws {
        let captured = Mutex<Bool?>(nil)
        let flow = ThrowingFlow(of: 1)
        try await flow.onCompletion { error in
            captured.withLock { $0 = (error == nil) }
        }.probing { tester in
            try await tester.expectValue(1)
            try await tester.expectCompletion()
        }
        #expect(captured.withLock { $0 } == true)
    }

    @Test("ThrowingFlow.onCompletion receives error on failure")
    func onCompletionError() async throws {
        struct Boom: Error, Equatable {}
        let captured = Mutex<Bool>(false)
        let flow = ThrowingFlow<Int> { _ in throw Boom() }
        try await flow.onCompletion { error in
            captured.withLock { $0 = (error != nil) }
        }.probing { tester in
            try await tester.expectError(Boom())
        }
        #expect(captured.withLock { $0 } == true)
    }
}

@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
private final class TaggedTaskExecutor: TaskExecutor {
    private let queue: DispatchQueue
    private let key = DispatchSpecificKey<Int>()
    let token: Int
    let enqueuedCount = Mutex(0)

    init(label: String, token: Int) {
        self.queue = DispatchQueue(label: label)
        self.token = token
        self.queue.setSpecific(key: key, value: token)
    }

    var isCurrent: Bool {
        DispatchQueue.getSpecific(key: key) == token
    }

    func enqueue(_ job: consuming ExecutorJob) {
        enqueuedCount.withLock { $0 += 1 }
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

private struct FlowOnBoom: Error, Equatable {
    let code: Int
}

private struct FlowOnSplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("flowOn operator", .timeLimit(.minutes(1)))
struct FlowOnTests {
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("Flow.flowOn(_:) runs upstream on the given executor and keeps downstream off it")
    func flowOnExecutorIsolatesUpstream() async {
        let executor = TaggedTaskExecutor(label: "FlowOnTests.flow", token: 1)
        defer { withExtendedLifetime(executor) {} }

        let upstreamOnExecutor = Recorder<Bool>()
        let downstreamOnExecutor = Recorder<Bool>()

        let flow = Flow<Int> { collector in
            for v in 1...3 {
                upstreamOnExecutor.record(executor.isCurrent)
                await collector.emit(v)
            }
        }
        .flowOn(executor)

        let received = Recorder<Int>()
        await flow.collect { value in
            downstreamOnExecutor.record(executor.isCurrent)
            received.record(value)
        }

        #expect(received.elements == [1, 2, 3])
        #expect(upstreamOnExecutor.elements == [true, true, true])
        #expect(downstreamOnExecutor.elements == [false, false, false])
        #expect(executor.enqueuedCount.withLock { $0 } > 0)
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    @Test("ThrowingFlow.flowOn(_:) runs upstream on executor, drains values before error, and cancels on downstream error")
    func throwingFlowOnExecutor() async throws {
        let executor = TaggedTaskExecutor(label: "FlowOnTests.throwing", token: 2)
        defer { withExtendedLifetime(executor) {} }

        let upstreamOnExecutor = Recorder<Bool>()
        let failing = ThrowingFlow<Int> { collector in
            upstreamOnExecutor.record(executor.isCurrent)
            try await collector.emit(10)
            upstreamOnExecutor.record(executor.isCurrent)
            try await collector.emit(20)
            throw FlowOnBoom(code: 1)
        }.flowOn(executor)

        let received = Recorder<Int>()
        await #expect(throws: FlowOnBoom(code: 1)) {
            try await failing.collect { received.record($0) }
        }
        #expect(received.elements == [10, 20])
        #expect(upstreamOnExecutor.elements == [true, true])

        // Downstream error cancels an open upstream immediately.
        let upstreamCancelled = Signal()
        let open = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }.flowOn(executor)

        let task = Task {
            try await open.collect { _ in throw FlowOnBoom(code: 2) }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "downstream error was held by open upstream")
        await #expect(throws: FlowOnBoom(code: 2)) { try await task.value }
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "open upstream was never cancelled")
    }

    @Test("flowOn(priority:) runs upstream at the requested priority and cancels cleanly")
    func flowOnPriority() async throws {
        let recorded = Recorder<TaskPriority>()
        let values = await Flow<Int> { collector in
            recorded.record(Task.currentPriority)
            await collector.emit(1)
            await collector.emit(2)
        }
        .flowOn(priority: .utility)
        .toArray()

        #expect(values == [1, 2])
        #expect(recorded.elements == [.utility])

        let upstreamCancelled = Signal()
        let open = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }.flowOn(priority: .background)

        let task = Task {
            try await open.collect { _ in throw FlowOnBoom(code: 3) }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "downstream error was held by open upstream")
        await #expect(throws: FlowOnBoom(code: 3)) { try await task.value }
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "open upstream was never cancelled")
    }

    @Test("Seeded fuzz: flowOn preserves order and failure semantics")
    func seededFuzzFlowOn() async throws {
        let seed: UInt64 = 20_261_220
        print("FlowOnTests fuzz seed: \(seed)")
        var rng = FlowOnSplitMix64(state: seed)

        for round in 0..<60 {
            let count = Int.random(in: 0...20, using: &rng)
            let values = Array(0..<count)
            let shouldFail = Int.random(in: 0...3, using: &rng) == 0

            let gotFlow = await Flow(values).flowOn(priority: .utility).toArray()
            #expect(gotFlow == values, "Flow round \(round), seed \(seed)")

            let throwing = ThrowingFlow<Int> { collector in
                for v in values { try await collector.emit(v) }
                if shouldFail { throw FlowOnBoom(code: round) }
            }.flowOn(priority: .utility)

            let received = Recorder<Int>()
            var caught: FlowOnBoom?
            do {
                try await throwing.collect { received.record($0) }
            } catch let boom as FlowOnBoom {
                caught = boom
            }
            #expect(received.elements == values, "ThrowingFlow values round \(round), seed \(seed)")
            #expect(caught == (shouldFail ? FlowOnBoom(code: round) : nil), "ThrowingFlow error round \(round), seed \(seed)")
        }
    }
}
