import Foundation
import FlowSharedModels

/// Bounds the number of unconsumed values in flight under `onBufferOverflow: .suspend`.
///
/// Backed by a `Mutex` so synchronous `tryAcquire()`, async `acquire(id:)`, and
/// blocking `acquireBlocking()` all share the same FIFO waiter queue and capacity
/// accounting without actor hops.
internal final class SendGate: Sendable {
    internal enum TryAcquireResult: Sendable {
        case acquired
        case full
        case closed
    }

    private final class BlockingWaiter: @unchecked Sendable {
        private let condition = NSCondition()
        private var resolved = false
        private var granted = false

        func wait() -> Bool {
            condition.lock()
            while !resolved {
                condition.wait()
            }
            let result = granted
            condition.unlock()
            return result
        }

        func resume(returning value: Bool) {
            condition.lock()
            granted = value
            resolved = true
            condition.signal()
            condition.unlock()
        }
    }

    private enum Waiter {
        case async(id: UUID, continuation: CheckedContinuation<Bool, Never>)
        case blocking(BlockingWaiter)
    }

    private struct State {
        let capacity: Int
        var inFlight = 0
        var closed = false
        var waiters: [Waiter] = []
        var cancelledIDs: Set<UUID> = []
    }

    private let state: Mutex<State>

    internal init(capacity: Int) {
        self.state = Mutex(State(capacity: capacity))
    }

    /// Attempts to claim a buffer slot without suspending or blocking.
    internal func tryAcquire() -> TryAcquireResult {
        state.withLock { s in
            guard !s.closed else { return .closed }
            guard s.inFlight < s.capacity else { return .full }
            s.inFlight += 1
            return .acquired
        }
    }

    /// Acquires a slot asynchronously, suspending while `capacity` values are unconsumed.
    internal func acquire(id: UUID) async -> Bool {
        if Task.isCancelled { return false }
        return await withCheckedContinuation { continuation in
            let immediate: Bool? = state.withLock { s in
                guard !s.closed else { return false }
                guard s.cancelledIDs.remove(id) == nil else { return false }
                if s.inFlight < s.capacity {
                    s.inFlight += 1
                    return true
                }
                s.waiters.append(.async(id: id, continuation: continuation))
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    private enum BlockingAcquireOutcome {
        case acquired
        case closed
        case parked(BlockingWaiter)
    }

    /// Blocks the calling thread until a slot is available or the channel closes.
    /// Call only from threads outside the Swift cooperative pool.
    internal func acquireBlocking() -> Bool {
        let outcome: BlockingAcquireOutcome = state.withLock { s in
            guard !s.closed else { return .closed }
            if s.inFlight < s.capacity {
                s.inFlight += 1
                return .acquired
            }
            let w = BlockingWaiter()
            s.waiters.append(.blocking(w))
            return .parked(w)
        }
        switch outcome {
        case .acquired:
            return true
        case .closed:
            return false
        case .parked(let waiter):
            return waiter.wait()
        }
    }

    /// Wakes the async waiter registered under `id` with `false`, or records the
    /// ID so a not-yet-registered `acquire` refuses immediately.
    internal func cancel(id: UUID) {
        let continuation: CheckedContinuation<Bool, Never>? = state.withLock { s in
            if let index = s.waiters.firstIndex(where: {
                if case .async(let waiterID, _) = $0 { return waiterID == id }
                return false
            }) {
                if case .async(_, let cont) = s.waiters.remove(at: index) {
                    return cont
                }
            }
            s.cancelledIDs.insert(id)
            return nil
        }
        continuation?.resume(returning: false)
    }

    /// Frees one slot after the consumer processed a value, transferring the
    /// slot directly to the oldest waiting sender when one is parked.
    internal func release() {
        let next: Waiter? = state.withLock { s in
            if !s.waiters.isEmpty {
                return s.waiters.removeFirst()
            }
            if s.inFlight > 0 {
                s.inFlight -= 1
            }
            return nil
        }
        switch next {
        case .async(_, let continuation):
            continuation.resume(returning: true)
        case .blocking(let waiter):
            waiter.resume(returning: true)
        case nil:
            break
        }
    }

    /// Closes the gate so every parked waiter and every future acquire resolves to `false`.
    internal func close() {
        let pending: [Waiter] = state.withLock { s in
            guard !s.closed else { return [] }
            s.closed = true
            let list = s.waiters
            s.waiters.removeAll()
            return list
        }
        for waiter in pending {
            switch waiter {
            case .async(_, let continuation):
                continuation.resume(returning: false)
            case .blocking(let blocking):
                blocking.resume(returning: false)
            }
        }
    }
}
