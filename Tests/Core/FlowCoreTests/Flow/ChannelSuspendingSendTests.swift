import Testing
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowCore
import Dispatch

/// Yields a bounded number of times so a "did not happen" assertion gives the
/// wrong behaviour every scheduling chance to occur before it is checked.
private func settle() async {
    for _ in 0..<100 { await Task.yield() }
}

/// Collects the flow to completion into an array. FlowCoreTests cannot use
/// FlowOperators' `toArray`, so this local equivalent keeps the tests direct.
private func collectAll<Element: Sendable>(_ flow: Flow<Element>) async -> [Element] {
    let values = Mutex<[Element]>([])
    await flow.collect { value in values.withLock { $0.append(value) } }
    return values.withLock { $0 }
}

@Suite("ProducerScope.send (suspending)")
struct ChannelSuspendingSendTests {
    // MARK: - Success

    @Test("send suspends the producer while the buffer is full and delivers in order")
    func sendBackpressuresProducer() async throws {
        // Orderable event log: the producer records after each send returns,
        // the consumer records as it processes. With capacity 1 the second
        // send may only return after the consumer has processed the first value.
        let log = Recorder<String>()
        let releaseFirst = Signal()
        let releaseSecond = Signal()

        let flow = Flow<Int>.channelFlow(bufferCapacity: 1, onBufferOverflow: .suspend) { scope in
            let first = await scope.send(1)
            log.record("sent-1:\(first)")
            let second = await scope.send(2)
            log.record("sent-2:\(second)")
            scope.close()
        }

        let collector = Task {
            await flow.collect { value in
                // Hold each value until the test releases it.
                if value == 1 { await releaseFirst.wait() } else { await releaseSecond.wait() }
                log.record("consumed-\(value)")
            }
        }

        try #require(await log.records(safetyNet: .seconds(5)) { $0.contains("sent-1:enqueued") }, "first send never enqueued")
        await settle()
        #expect(
            !log.elements.contains { $0.hasPrefix("sent-2") },
            "with capacity 1 and an unconsumed value, the second send must stay suspended"
        )

        releaseFirst.fire()
        try #require(await log.records(safetyNet: .seconds(5)) { $0.contains { $0.hasPrefix("sent-2") } }, "second send never resumed")
        let entries = log.elements
        let consumedFirst = entries.firstIndex(of: "consumed-1")
        let sentSecond = entries.firstIndex(of: "sent-2:enqueued")
        #expect(consumedFirst != nil && sentSecond != nil && consumedFirst! < sentSecond!,
                "the suspended send may only resume after the consumer processes the first value")

        releaseSecond.fire()
        await collector.value
        #expect(log.elements.contains("consumed-2"), "all values delivered in order")
    }

    @Test("send does not suspend under dropping policies or an unbounded channel")
    func sendDoesNotSuspendWithoutSuspendPolicy() async {
        // No consumer processes anything until the producer has finished all
        // sends, so any send-side suspension would deadlock-fail the test.
        let done = Mutex(false)
        let dropping = Flow<Int>.channelFlow(bufferCapacity: 1, onBufferOverflow: .dropOldest) { scope in
            for value in 1...5 { await scope.send(value) }
            done.withLock { $0 = true }
            scope.close()
        }
        _ = await collectAll(dropping)
        #expect(done.withLock { $0 })

        let doneUnbounded = Mutex(false)
        let unbounded = Flow<Int>.channelFlow(bufferCapacity: 0, onBufferOverflow: .suspend) { scope in
            for value in 1...100 { await scope.send(value) }
            doneUnbounded.withLock { $0 = true }
            scope.close()
        }
        let values = await collectAll(unbounded)
        #expect(doneUnbounded.withLock { $0 })
        #expect(values == Array(1...100))
    }

    // MARK: - Misuse

    @Test("send after close returns .closed and delivers nothing")
    func sendAfterClose() async throws {
        let afterCloseResult = Recorder<ChannelSendResult>()
        let flow = Flow<Int>.channelFlow(bufferCapacity: 1, onBufferOverflow: .suspend) { scope in
            await scope.send(1)
            scope.close()
            let result = await scope.send(2)
            afterCloseResult.record(result)
        }
        let received = await collectAll(flow)
        #expect(received == [1])
        try #require(await afterCloseResult.records(atLeast: 1, safetyNet: .seconds(5)), "send after close never recorded result")
        #expect(afterCloseResult.last == .closed, "send after close is rejected, not buffered")
    }

    // MARK: - Fuzz / adversarial

    @Test("cancellation racing a suspended send unblocks the producer with .closed")
    func cancellationUnblocksSuspendedSend() async throws {
        let producerExited = Signal()
        let suspendedResult = Mutex<ChannelSendResult?>(nil)
        let firstDelivered = Signal()

        let flow = Flow<Int>.channelFlow(bufferCapacity: 1, onBufferOverflow: .suspend) { scope in
            await scope.send(1)
            // The consumer never frees the slot, so this send parks until the
            // collector is cancelled.
            let result = await scope.send(2)
            suspendedResult.withLock { $0 = result }
            producerExited.fire()
        }

        let deliveredAfterTermination = Mutex(false)
        let collector = Task {
            await flow.collect { value in
                if value == 1 {
                    firstDelivered.fire()
                    // Park the consumer until cancellation tears it down.
                    await parkUntilCancelled()
                } else {
                    deliveredAfterTermination.withLock { $0 = true }
                }
            }
        }
        try #require(await firstDelivered.fires(safetyNet: .seconds(5)), "first value was never delivered")

        collector.cancel()
        try #require(await producerExited.fires(safetyNet: .seconds(5)), "cancellation never unblocked the suspended producer")
        #expect(producerExited.hasFired, "cancellation must unblock the suspended producer")
        #expect(suspendedResult.withLock { $0 } == .closed, "a send interrupted by teardown reports .closed")

        await collector.value
        await settle()
        #expect(!deliveredAfterTermination.withLock { $0 }, "no value may be delivered after termination")
    }

    @Test("send storm racing cancellation delivers nothing after termination and never wedges")
    func sendStormRacingCancellation() async throws {
        for _ in 0..<25 {
            let producerExited = Signal()
            let received = Recorder<Void>()

            let flow = Flow<Int>.channelFlow(bufferCapacity: 2, onBufferOverflow: .suspend) { scope in
                var sent = 0
                while sent < 1_000 {
                    let result = await scope.send(sent)
                    if result == .closed { break }
                    sent += 1
                }
                producerExited.fire()
            }

            let collector = Task {
                await flow.collect { _ in
                    received.record(())
                }
            }
            try #require(await received.records(atLeast: 1, safetyNet: .seconds(5)), "storm collector never received a value")
            collector.cancel()
            await collector.value

            // The producer must always exit: either it finished its sends or
            // a send observed the closed channel; a leaked continuation would
            // leave this wait parked.
            try #require(await producerExited.fires(safetyNet: .seconds(5)), "storm producer never exited after cancellation")
            #expect(producerExited.hasFired, "producer must exit exactly once per teardown")

            let countAtTermination = received.count
            await settle()
            #expect(received.count == countAtTermination, "no delivery after termination")
        }
    }

    // MARK: - Synchronous backpressure (trySend under .suspend and trySendBlocking)

    @Test("trySend returns .dropped when buffer is full under .suspend")
    func trySendDropsWhenFullUnderSuspend() async throws {
        let firstReceived = Signal()
        let releaseConsumer = Signal()
        let producerDone = Signal()
        let droppedCount = Mutex(0)
        let enqueuedCount = Mutex(0)

        let flow = Flow<Int>.callbackFlow(bufferCapacity: 2, onBufferOverflow: .suspend) { scope in
            #expect(scope.trySend(0) == .enqueued)
            #expect(await firstReceived.fires(safetyNet: .seconds(5)), "first value never arrived")
            for value in 1...100 {
                switch scope.trySend(value) {
                case .enqueued:
                    enqueuedCount.withLock { $0 += 1 }
                case .dropped:
                    droppedCount.withLock { $0 += 1 }
                case .closed:
                    break
                }
            }
            producerDone.fire()
            scope.close()
            await scope.awaitClose()
        }

        let received = Recorder<Int>()
        let task = Task {
            await flow.collect { value in
                received.record(value)
                if value == 0 {
                    firstReceived.fire()
                    await releaseConsumer.wait()
                }
            }
        }
        defer {
            releaseConsumer.fire()
            task.cancel()
        }

        try #require(await producerDone.fires(safetyNet: .seconds(5)), "producer stalled on trySend")
        releaseConsumer.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "collection never completed")
        // Value 0 is held by consumer (occupying 1 slot), so at most 1 more fits before drops.
        #expect(enqueuedCount.withLock { $0 } <= 2)
        #expect(droppedCount.withLock { $0 } >= 98)
        #expect(received.elements.count == 1 + enqueuedCount.withLock { $0 })
    }

    @Test("trySendBlocking backpressures an off-pool thread under .suspend without losing values")
    func trySendBlockingBackpressuresOffPoolThread() async throws {
        let queue = DispatchQueue(label: "ChannelSuspendingSendTests.blocking")
        let firstReceived = Signal()
        let releaseFirst = Signal()
        let log = Recorder<String>()

        let flow = Flow<Int>.callbackFlow(bufferCapacity: 1, onBufferOverflow: .suspend) { scope in
            queue.async {
                let r1 = scope.trySendBlocking(1)
                log.record("sent-1:\(r1)")
                let r2 = scope.trySendBlocking(2)
                log.record("sent-2:\(r2)")
                let r3 = scope.trySendBlocking(3)
                log.record("sent-3:\(r3)")
                scope.close()
            }
            await scope.awaitClose()
        }

        let received = Recorder<Int>()
        let task = Task {
            await flow.collect { value in
                received.record(value)
                if value == 1 {
                    firstReceived.fire()
                    await releaseFirst.wait()
                }
                log.record("done-\(value)")
            }
        }
        defer {
            releaseFirst.fire()
            task.cancel()
        }

        try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never arrived")
        try #require(await log.records(atLeast: 1, safetyNet: .seconds(5)), "first blocking send never returned")
        await settle()
        #expect(!log.elements.contains { $0.hasPrefix("sent-2") }, "capacity 1 must block the second trySendBlocking until value 1 is done")

        releaseFirst.fire()
        try #require(await task.returns(safetyNet: .seconds(5)), "blocking callbackFlow never completed")
        #expect(received.elements == [1, 2, 3])
    }

    @Test("trySendBlocking on a rendezvous channel unblocks with .closed when collector cancels")
    func trySendBlockingRendezvousUnblocksOnCancel() async throws {
        let queue = DispatchQueue(label: "ChannelSuspendingSendTests.rendezvousBlocking")
        let firstReceived = Signal()
        let blockedFinished = Signal()
        let blockedResult = Mutex<ChannelSendResult?>(nil)

        let flow = Flow<Int>.callbackFlow(capacity: .rendezvous) { scope in
            queue.async {
                _ = scope.trySendBlocking(1)
                let second = scope.trySendBlocking(2)
                blockedResult.withLock { $0 = second }
                blockedFinished.fire()
            }
            await scope.awaitClose()
        }

        let task = Task {
            await flow.collect { value in
                if value == 1 {
                    firstReceived.fire()
                    await parkUntilCancelled()
                }
            }
        }
        defer { task.cancel() }

        try #require(await firstReceived.fires(safetyNet: .seconds(5)), "first value never reached collector")
        task.cancel()
        try #require(await blockedFinished.fires(safetyNet: .seconds(5)), "blocked trySendBlocking never woke on cancel")
        #expect(blockedResult.withLock { $0 } == .closed)
    }

    @Test("ThrowingProducerScope.trySendBlocking delivers all values and reports error")
    func throwingTrySendBlockingDeliversAndFails() async throws {
        struct SyncBoom: Error, Equatable {}
        let queue = DispatchQueue(label: "ChannelSuspendingSendTests.throwingBlocking")

        let flow = ThrowingFlow<Int>.callbackFlow(bufferCapacity: 2, onBufferOverflow: .suspend) { scope in
            queue.async {
                for value in 1...10 {
                    _ = scope.trySendBlocking(value)
                }
                scope.close(throwing: SyncBoom())
            }
            await scope.awaitClose()
        }

        let received = Recorder<Int>()
        await #expect(throws: SyncBoom()) {
            try await flow.collect { received.record($0) }
        }
        #expect(received.elements == Array(1...10))
    }
}
