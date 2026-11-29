import FlowTesting

/// Whether `wait` returns within a wall-clock safety net, for a bounded call
/// to a push-based waiter such as `waitForSubscribers` or `waitForValue`.
///
/// The waiter returns as soon as the event it waits for happens, so a correct
/// run never reaches the safety net. A waiter that never returns, or throws,
/// makes this return `false`, and the caller fails its assertion by name
/// instead of parking the run.
package func waitReturns(
    safetyNet: Duration = .seconds(5),
    _ wait: @escaping @Sendable () async throws -> Void
) async -> Bool {
    (try? await withThrowingTimeout(safetyNet) {
        try await wait()
        return true
    }) ?? false
}
