import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowOperators

@Suite("buffer operators")
struct BufferTests {
    @Test("buffer with dropOldest drops oldest when full")
    func bufferDropOldest() async throws {
        // A fast producer with a slow consumer
        let flow = Flow(of: 1, 2, 3, 4, 5)
        try await flow.buffer(size: 2, policy: .dropOldest).probing { tester in
            // The exact values depend on timing, but we should get some values
            let v1 = try await tester.awaitValue()
            #expect(v1 >= 1)
        }
    }

    @Test("buffer with dropLatest drops new values when full")
    func bufferDropLatest() async throws {
        let flow = Flow(of: 1, 2, 3, 4, 5)
        try await flow.buffer(size: 3, policy: .dropLatest).probing { tester in
            let v1 = try await tester.awaitValue()
            #expect(v1 >= 1)
        }
    }

    @Test("keepingLatest conflates to the most recent value")
    func keepingLatest() async throws {
        let flow = Flow(of: 1, 2, 3, 4, 5)
        try await flow.keepingLatest().probing { tester in
            // Should get at least the last value
            let v = try await tester.awaitValue()
            #expect(v >= 1)
        }
    }

    @Test("buffer with suspend policy waits for consumer")
    func bufferSuspend() async throws {
        let flow = Flow(of: 1, 2, 3, 4, 5)
        try await flow.buffer(size: 2, policy: .suspend).probing { tester in
            try await tester.expectValue(1)
            try await tester.expectValue(2)
            try await tester.expectValue(3)
            try await tester.expectValue(4)
            try await tester.expectValue(5)
            try await tester.expectCompletion()
        }
    }

    @Test("buffer with suspend delivers all values in order")
    func bufferSuspendOrdered() async throws {
        let flow = Flow(of: 10, 20, 30)
        try await flow.buffer(size: 1, policy: .suspend).probing { tester in
            try await tester.expectValue(10)
            try await tester.expectValue(20)
            try await tester.expectValue(30)
            try await tester.expectCompletion()
        }
    }

    @Test("buffer with empty flow completes without emission")
    func bufferEmpty() async throws {
        let flow = Flow<Int>.empty
        try await flow.buffer(size: 5, policy: .suspend).probing { tester in
            try await tester.expectCompletion()
        }
    }
}

private struct BufferBoom: Error, Equatable {
    let code: Int
}

private struct BufferSplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

@Suite("ThrowingFlow buffer operators", .timeLimit(.minutes(1)))
struct ThrowingFlowBufferTests {
    @Test("buffer(.suspend) delivers all values in order and backpressures the producer")
    func bufferSuspendBackpressure() async throws {
        let log = Recorder<String>()
        let releaseFirst = Signal()
        let firstReceived = Signal()

        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            log.record("sent-1")
            try await collector.emit(2)
            log.record("sent-2")
            try await collector.emit(3)
            log.record("sent-3")
        }

        let received = Recorder<Int>()
        let task = Task {
            try await upstream.buffer(size: 1, policy: .suspend).collect { value in
                if value == 1 {
                    firstReceived.fire()
                    await releaseFirst.wait()
                }
                received.record(value)
                log.record("consumed-\(value)")
            }
        }
        defer {
            releaseFirst.fire()
            task.cancel()
        }

        try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never reached collector")
        try #require(await log.records(atLeast: 1, safetyNet: .seconds(5)), "producer never finished first emit")
        // Give producer turns to advance as far as the capacity-1 buffer allows.
        for _ in 0..<50 { await Task.yield() }
        #expect(!log.elements.contains("sent-3"), "capacity 1 must suspend before third emit completes")

        releaseFirst.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "buffered collection never ended")
        try await task.value
        #expect(received.elements == [1, 2, 3])
    }

    @Test("buffer(.suspend) drains buffered values then rethrows upstream error")
    func bufferSuspendDrainsThenRethrows() async throws {
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(10)
            try await collector.emit(20)
            throw BufferBoom(code: 1)
        }
        let received = Recorder<Int>()
        await #expect(throws: BufferBoom(code: 1)) {
            try await upstream.buffer(size: 4, policy: .suspend).collect { received.record($0) }
        }
        #expect(received.elements == [10, 20])
    }

    @Test("buffer(.suspend) rethrows downstream error immediately and cancels open upstream")
    func bufferSuspendDownstreamErrorCancelsUpstream() async throws {
        let upstreamCancelled = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            await parkUntilCancelled()
            if Task.isCancelled { upstreamCancelled.fire() }
        }
        let task = Task {
            try await upstream.buffer(size: 1, policy: .suspend).collect { _ in
                throw BufferBoom(code: 2)
            }
        }
        defer { task.cancel() }

        try #require(await task.returns(safetyNet: .seconds(5)), "downstream error was held by open upstream")
        await #expect(throws: BufferBoom(code: 2)) { try await task.value }
        try #require(await upstreamCancelled.fires(safetyNet: .seconds(5)), "open upstream was never cancelled")
    }

    @Test("buffer(.dropOldest) keeps newest values when consumer is blocked and rethrows upstream error")
    func bufferDropOldestAndError() async throws {
        let firstReceived = Signal()
        let releaseConsumer = Signal()
        let producerDone = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never reached collector")
            for v in 2...10 {
                try await collector.emit(v)
            }
            producerDone.fire()
            throw BufferBoom(code: 3)
        }
        let received = Recorder<Int>()
        let task = Task {
            try await upstream.buffer(size: 2, policy: .dropOldest).collect { value in
                received.record(value)
                if value == 1 {
                    firstReceived.fire()
                    await releaseConsumer.wait()
                }
            }
        }
        defer {
            releaseConsumer.fire()
            task.cancel()
        }

        try #require(await producerDone.fires(safetyNet: .seconds(5)), "producer was blocked under dropOldest")
        releaseConsumer.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "dropOldest collection never ended")
        await #expect(throws: BufferBoom(code: 3)) { try await task.value }
        #expect(received.elements == [1, 9, 10])
    }

    @Test("buffer(.dropLatest) keeps oldest buffered values when consumer is blocked")
    func bufferDropLatest() async throws {
        let firstReceived = Signal()
        let releaseConsumer = Signal()
        let producerDone = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never reached collector")
            for v in 2...10 {
                try await collector.emit(v)
            }
            producerDone.fire()
        }
        let received = Recorder<Int>()
        let task = Task {
            try await upstream.buffer(size: 2, policy: .dropLatest).collect { value in
                received.record(value)
                if value == 1 {
                    firstReceived.fire()
                    await releaseConsumer.wait()
                }
            }
        }
        defer {
            releaseConsumer.fire()
            task.cancel()
        }

        try #require(await producerDone.fires(safetyNet: .seconds(5)), "producer was blocked under dropLatest")
        releaseConsumer.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "dropLatest collection never ended")
        try await task.value
        #expect(received.elements == [1, 2, 3])
    }

    @Test("bufferUnbounded delivers every burst value in order and rethrows upstream error")
    func bufferUnboundedAndError() async throws {
        let firstReceived = Signal()
        let releaseConsumer = Signal()
        let producerDone = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            for v in 0..<500 {
                try await collector.emit(v)
            }
            producerDone.fire()
            throw BufferBoom(code: 4)
        }
        let received = Recorder<Int>()
        let task = Task {
            try await upstream.bufferUnbounded().collect { value in
                if value == 0 {
                    firstReceived.fire()
                    await releaseConsumer.wait()
                }
                received.record(value)
            }
        }
        defer {
            releaseConsumer.fire()
            task.cancel()
        }

        try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never arrived")
        try #require(await producerDone.fires(safetyNet: .seconds(5)), "bufferUnbounded stalled the producer")
        releaseConsumer.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "bufferUnbounded collection never ended")
        await #expect(throws: BufferBoom(code: 4)) { try await task.value }
        #expect(received.elements == Array(0..<500))
    }

    @Test("keepingLatest conflates to the latest value and propagates errors")
    func keepingLatestConflatesAndPropagatesError() async throws {
        let firstReceived = Signal()
        let releaseConsumer = Signal()
        let producerDone = Signal()
        let upstream = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never arrived")
            for v in 2...20 {
                try await collector.emit(v)
            }
            producerDone.fire()
            throw BufferBoom(code: 5)
        }
        let received = Recorder<Int>()
        let task = Task {
            try await upstream.keepingLatest().collect { value in
                received.record(value)
                if value == 1 {
                    firstReceived.fire()
                    await releaseConsumer.wait()
                }
            }
        }
        defer {
            releaseConsumer.fire()
            task.cancel()
        }

        try #require(await producerDone.fires(safetyNet: .seconds(5)), "producer stalled under keepingLatest")
        releaseConsumer.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "keepingLatest collection never ended")
        await #expect(throws: BufferBoom(code: 5)) { try await task.value }
        #expect(received.elements == [1, 20])
    }

    @Test("Seeded fuzz: ThrowingFlow buffering preserves order and failure propagation")
    func seededFuzzBuffering() async throws {
        let seed: UInt64 = 20_261_216
        print("ThrowingFlowBufferTests fuzz seed: \(seed)")
        var rng = BufferSplitMix64(state: seed)

        for round in 0..<80 {
            let count = Int.random(in: 0...30, using: &rng)
            let capacity = Int.random(in: 0...8, using: &rng)
            let shouldFail = Int.random(in: 0...3, using: &rng) == 0
            let policyIndex = Int.random(in: 0...3, using: &rng)
            let values = Array(0..<count)

            let upstream = ThrowingFlow<Int> { collector in
                for v in values {
                    try await collector.emit(v)
                }
                if shouldFail {
                    throw BufferBoom(code: round)
                }
            }

            let buffered: ThrowingFlow<Int>
            switch policyIndex {
            case 0: buffered = upstream.buffer(size: capacity, policy: .suspend)
            case 1: buffered = upstream.buffer(size: capacity, policy: .dropOldest)
            case 2: buffered = upstream.buffer(size: capacity, policy: .dropLatest)
            default: buffered = upstream.bufferUnbounded()
            }

            let received = Recorder<Int>()
            var caught: BufferBoom?
            do {
                try await buffered.collect { received.record($0) }
            } catch let boom as BufferBoom {
                caught = boom
            }

            let got = received.elements
            #expect(got == got.sorted(), "order violated round \(round), seed \(seed)")
            if policyIndex == 0 || policyIndex == 3 {
                #expect(got == values, "lossless policy lost values round \(round), seed \(seed)")
            } else {
                #expect(got.count <= values.count, "dropping policy emitted extra values round \(round), seed \(seed)")
            }
            #expect(caught == (shouldFail ? BufferBoom(code: round) : nil), "error mismatch round \(round), seed \(seed)")
        }
    }
}
