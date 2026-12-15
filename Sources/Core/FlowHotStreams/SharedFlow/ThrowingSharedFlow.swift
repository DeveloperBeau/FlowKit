public import FlowCore

/// A hot multicast stream that can terminate with an error delivered to all current and future collectors.
public protocol ThrowingSharedFlow<Element>: Sendable {
    associatedtype Element: Sendable

    /// The number of collectors currently attached to this shared flow.
    var subscriptionCount: Int { get async }

    /// Returns a throwing flow that delivers emissions and any terminal upstream failure.
    func asThrowingFlow() -> ThrowingFlow<Element>
}
