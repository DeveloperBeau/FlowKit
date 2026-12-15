public import FlowCore

/// A hot observable state holder backed by a throwing flow that delivers any upstream failure to all current and future collectors.
public protocol ThrowingStateFlow<Element>: Sendable {
    associatedtype Element: Sendable

    /// The latest state value read synchronously.
    var value: Element { get }

    /// Returns a throwing flow that emits the current value, subsequent updates, and any terminal upstream failure.
    func asThrowingFlow() -> ThrowingFlow<Element>
}
