import Foundation
import FlowSharedModels

/// Zero-capacity synchronous handoff channel for ``ChannelCapacity/rendezvous``.
///
/// Every `send` suspends until a collector calls `receive`, and `trySend`
/// succeeds only when a collector is already parked waiting for a value.
internal final class RendezvousChannel<Element: Sendable>: Sendable {
    private final class BlockingSenderWaiter: @unchecked Sendable {
        private let condition = NSCondition()
        private var resolved = false
        private var result: ChannelSendResult = .closed

        func wait() -> ChannelSendResult {
            condition.lock()
            while !resolved {
                condition.wait()
            }
            let r = result
            condition.unlock()
            return r
        }

        func resume(returning value: ChannelSendResult) {
            condition.lock()
            result = value
            resolved = true
            condition.signal()
            condition.unlock()
        }
    }

    private enum SenderResolution {
        case async(CheckedContinuation<ChannelSendResult, Never>)
        case blocking(BlockingSenderWaiter)

        func resume(returning result: ChannelSendResult) {
            switch self {
            case .async(let continuation):
                continuation.resume(returning: result)
            case .blocking(let waiter):
                waiter.resume(returning: result)
            }
        }
    }

    private struct PendingSender {
        let id: UUID
        let value: Element
        let resolution: SenderResolution
    }

    private struct State {
        var senders: [PendingSender] = []
        var receiver: CheckedContinuation<Element?, Never>?
        var receiverCancelled = false
        var cancelledSenderIDs: Set<UUID> = []
        var closed = false
    }

    private enum SendAction {
        case immediate(ChannelSendResult)
        case handoff(CheckedContinuation<Element?, Never>)
        case parked
    }

    private enum ReceiveAction {
        case value(Element, SenderResolution)
        case finish
        case parked
    }

    private let state = Mutex(State())

    /// Hands `value` directly to a parked receiver, or returns `.dropped` when
    /// no receiver is waiting, or `.closed` once the channel has ended.
    internal func trySend(_ value: Element) -> ChannelSendResult {
        let outcome: (result: ChannelSendResult, receiver: CheckedContinuation<Element?, Never>?) = state.withLock { s in
            guard !s.closed else { return (.closed, nil) }
            if let receiver = s.receiver {
                s.receiver = nil
                return (.enqueued, receiver)
            }
            return (.dropped, nil)
        }
        outcome.receiver?.resume(returning: value)
        return outcome.result
    }

    /// Suspends until a collector takes `value`, or returns `.closed` if the
    /// channel closes or the sender task is cancelled.
    internal func send(_ value: Element) async -> ChannelSendResult {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let action: SendAction = state.withLock { s in
                    guard !s.closed else { return .immediate(.closed) }
                    guard s.cancelledSenderIDs.remove(id) == nil else { return .immediate(.closed) }
                    if let receiver = s.receiver {
                        s.receiver = nil
                        return .handoff(receiver)
                    }
                    s.senders.append(PendingSender(id: id, value: value, resolution: .async(continuation)))
                    return .parked
                }
                switch action {
                case .immediate(let result):
                    continuation.resume(returning: result)
                case .handoff(let receiver):
                    receiver.resume(returning: value)
                    continuation.resume(returning: .enqueued)
                case .parked:
                    break
                }
            }
        } onCancel: {
            cancelSend(id: id)
        }
    }

    /// Blocks the calling thread until a collector takes `value` or the channel closes.
    /// Call only from threads outside the Swift cooperative pool.
    internal func sendBlocking(_ value: Element) -> ChannelSendResult {
        let waiter = BlockingSenderWaiter()
        let action: SendAction = state.withLock { s in
            guard !s.closed else { return .immediate(.closed) }
            if let receiver = s.receiver {
                s.receiver = nil
                return .handoff(receiver)
            }
            s.senders.append(PendingSender(id: UUID(), value: value, resolution: .blocking(waiter)))
            return .parked
        }
        switch action {
        case .immediate(let result):
            return result
        case .handoff(let receiver):
            receiver.resume(returning: value)
            return .enqueued
        case .parked:
            return waiter.wait()
        }
    }

    /// Takes the next value from a parked sender, or suspends until a sender
    /// arrives or the channel closes.
    internal func receive() async -> Element? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let action: ReceiveAction = state.withLock { s in
                    if !s.senders.isEmpty {
                        let sender = s.senders.removeFirst()
                        return .value(sender.value, sender.resolution)
                    }
                    if s.closed {
                        return .finish
                    }
                    if s.receiverCancelled {
                        s.receiverCancelled = false
                        return .finish
                    }
                    s.receiver = continuation
                    return .parked
                }
                switch action {
                case .value(let element, let senderCont):
                    senderCont.resume(returning: .enqueued)
                    continuation.resume(returning: element)
                case .finish:
                    continuation.resume(returning: nil)
                case .parked:
                    break
                }
            }
        } onCancel: {
            cancelReceive()
        }
    }

    /// Closes the channel, waking all parked senders with `.closed` and any
    /// parked receiver with `nil`.
    internal func close() {
        let (senders, receiver): ([PendingSender], CheckedContinuation<Element?, Never>?) = state.withLock { s in
            guard !s.closed else { return ([], nil) }
            s.closed = true
            let pending = s.senders
            s.senders.removeAll()
            let r = s.receiver
            s.receiver = nil
            return (pending, r)
        }
        for sender in senders {
            sender.resolution.resume(returning: .closed)
        }
        receiver?.resume(returning: nil)
    }

    private func cancelSend(id: UUID) {
        let waiter: SenderResolution? = state.withLock { s in
            if let index = s.senders.firstIndex(where: { $0.id == id }) {
                return s.senders.remove(at: index).resolution
            }
            s.cancelledSenderIDs.insert(id)
            return nil
        }
        waiter?.resume(returning: .closed)
    }

    private func cancelReceive() {
        let receiver: CheckedContinuation<Element?, Never>? = state.withLock { s in
            if let r = s.receiver {
                s.receiver = nil
                return r
            }
            s.receiverCancelled = true
            return nil
        }
        receiver?.resume(returning: nil)
    }
}
