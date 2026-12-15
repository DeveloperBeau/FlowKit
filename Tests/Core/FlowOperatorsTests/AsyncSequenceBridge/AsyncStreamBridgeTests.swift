import Testing
import FlowCore
import FlowSharedModels
import FlowTesting
import FlowTestSupport
@testable import FlowOperators

@Suite("Flow.asAsyncStream bridge")
struct AsyncStreamBridgeTests {
    @Test("asAsyncStream yields all values from a finite flow")
    func yieldsAllValues() async {
        let flow = Flow(of: 1, 2, 3)
        let stream = flow.asAsyncStream()
        var received: [Int] = []
        for await value in stream {
            received.append(value)
        }
        #expect(received == [1, 2, 3])
    }

    @Test("asAsyncStream finishes when the flow completes")
    func finishesOnCompletion() async {
        let flow = Flow<String>.empty
        let stream = flow.asAsyncStream()
        var count = 0
        for await _ in stream {
            count += 1
        }
        #expect(count == 0)
    }

    @Test("asAsyncStream cancels collection when the stream is cancelled")
    func cancelsOnStreamCancellation() async throws {
        let wasCancelled = Signal()
        let started = Signal()
        // Observe cancellation by exiting the spin, not via
        // withTaskCancellationHandler: a cancel that races the handler's
        // registration can be missed by the runtime, whereas the isCancelled
        // flag is always visible to the spinning body.
        let flow = Flow<Int> { _ in
            started.fire()
            await parkUntilCancelled()
            wasCancelled.fire()
        }

        let task = Task {
            let stream = flow.asAsyncStream()
            for await _ in stream { break }
        }

        // Wait until the flow is actually collecting before cancelling.
        try #require(await started.fires(safetyNet: .seconds(5)), "bridged flow never started collecting")
        task.cancel()
        await task.value

        // The outer iteration task can finish before the flow's collection
        // task observes its cancellation; give it a bounded convergence
        // window so a genuine regression fails instead of hanging the suite.
        try #require(await wasCancelled.fires(safetyNet: .seconds(5)), "bridged flow was never cancelled after stream cancellation")
        #expect(wasCancelled.hasFired)
    }

    @Test("asAsyncThrowingStream yields all values from a finite throwing flow")
    func throwingYieldsAllValues() async throws {
        let flow = ThrowingFlow(of: 1, 2, 3)
        let stream = flow.asAsyncThrowingStream()
        var received: [Int] = []
        for try await value in stream {
            received.append(value)
        }
        #expect(received == [1, 2, 3])
    }

    @Test("asAsyncThrowingStream propagates errors")
    func throwingPropagatesErrors() async {
        struct BridgeError: Error, Equatable {}
        let flow = ThrowingFlow<Int> { collector in
            try await collector.emit(1)
            throw BridgeError()
        }
        let stream = flow.asAsyncThrowingStream()
        var received: [Int] = []
        do {
            for try await value in stream {
                received.append(value)
            }
            Issue.record("expected error")
        } catch is BridgeError {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(received == [1])
    }

    @Test("asAsyncThrowingStream cancels collection on stream cancellation")
    func throwingCancelsCollection() async throws {
        let wasCancelled = Signal()
        let started = Signal()
        // Observe cancellation by exiting the spin, not via
        // withTaskCancellationHandler: a cancel that races the handler's
        // registration can be missed by the runtime, whereas the isCancelled
        // flag is always visible to the spinning body.
        let flow = ThrowingFlow<Int> { _ in
            started.fire()
            await parkUntilCancelled()
            wasCancelled.fire()
        }

        let task = Task {
            let stream = flow.asAsyncThrowingStream()
            do {
                for try await _ in stream { break }
            } catch {}
        }

        // Wait until the flow is actually collecting before cancelling.
        try #require(await started.fires(safetyNet: .seconds(5)), "bridged throwing flow never started collecting")
        task.cancel()
        await task.value

        // The outer iteration task can finish before the flow's collection
        // task observes its cancellation; give it a bounded convergence
        // window so a genuine regression fails instead of hanging the suite.
        try #require(await wasCancelled.fires(safetyNet: .seconds(5)), "bridged throwing flow was never cancelled after stream cancellation")
        #expect(wasCancelled.hasFired)
    }
}
