public import FlowCore

/// A shared flow that can suspend until its subscriber count moves. Internal:
/// the public `SharedFlow` protocol gains no requirement, and tests reach the
/// waiters of a type-erased flow through this.
internal protocol SubscriberCountWaiting: Sendable {
    func waitForSubscribers(_ count: Int) async throws
    func waitForSubscribers(atMost count: Int) async throws
}

public protocol SharedFlow<Element>: Sendable {
    associatedtype Element: Sendable
    var subscriptionCount: Int { get async }
    func asFlow() -> Flow<Element>
}

/// Internal hook implemented by built-in `SharedFlow` types so `onSubscription`
/// registers the subscriber before running the hook.
internal protocol SubscribingSharedFlow<Element>: SharedFlow {
    func asFlow(
        onSubscription action: @escaping @Sendable (Collector<Element>) async -> Void
    ) -> Flow<Element>
}

extension SharedFlow {
    /// Returns a shared flow that runs `action` after each collector is registered and before any shared values are emitted.
    public func onSubscription(
        _ action: @escaping @Sendable (Collector<Element>) async -> Void
    ) -> any SharedFlow<Element> {
        OnSubscriptionSharedFlow(base: self, action: action)
    }

    /// Returns a shared flow that runs `action` after each collector is registered and before any shared values are emitted.
    public func onSubscription(
        _ action: @escaping @Sendable () async -> Void
    ) -> any SharedFlow<Element> {
        OnSubscriptionSharedFlow(base: self) { _ in await action() }
    }
}

private final class OnSubscriptionSharedFlow<Element: Sendable>: SharedFlow, SubscribingSharedFlow, SubscriberCountWaiting, @unchecked Sendable {
    private let base: any SharedFlow<Element>
    private let action: @Sendable (Collector<Element>) async -> Void

    init(
        base: any SharedFlow<Element>,
        action: @escaping @Sendable (Collector<Element>) async -> Void
    ) {
        self.base = base
        self.action = action
    }

    var subscriptionCount: Int {
        get async { await base.subscriptionCount }
    }

    func waitForSubscribers(_ count: Int) async throws {
        guard let waiting = base as? any SubscriberCountWaiting else { return }
        try await waiting.waitForSubscribers(count)
    }

    func waitForSubscribers(atMost count: Int) async throws {
        guard let waiting = base as? any SubscriberCountWaiting else { return }
        try await waiting.waitForSubscribers(atMost: count)
    }

    func asFlow() -> Flow<Element> {
        asFlow(onSubscription: { _ in })
    }

    func asFlow(
        onSubscription nextAction: @escaping @Sendable (Collector<Element>) async -> Void
    ) -> Flow<Element> {
        let firstAction = action
        let combined: @Sendable (Collector<Element>) async -> Void = { collector in
            await firstAction(collector)
            if !Task.isCancelled {
                await nextAction(collector)
            }
        }
        if let subscribing = base as? any SubscribingSharedFlow<Element> {
            return subscribing.asFlow(onSubscription: combined)
        }
        let baseFlow = base.asFlow()
        return Flow<Element> { collector in
            await combined(collector)
            if !Task.isCancelled {
                await baseFlow.collect { value in
                    await collector.emit(value)
                }
            }
        }
    }
}
