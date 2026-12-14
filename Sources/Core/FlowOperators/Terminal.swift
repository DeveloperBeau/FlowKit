public import FlowCore
import FlowSharedModels

// MARK: - first

extension Flow {
    /// Returns the first emitted value, then cancels the collection. Returns
    /// `nil` if the flow completes without emitting.
    ///
    /// A flow that never emits and never completes keeps this suspended; wrap
    /// the call in a timeout when the source may stay silent.
    public func first() async -> Element? {
        await first(where: { _ in true })
    }

    /// Returns the first value matching `predicate`, then cancels the
    /// collection. Returns `nil` if the flow completes without a match.
    public func first(
        where predicate: @escaping @Sendable (Element) -> Bool
    ) async -> Element? {
        let result = Mutex<Element?>(nil)
        await collectUntilStopped { value in
            result.withLock { found in
                // A producer can emit again before it sees the cancellation.
                guard found == nil else { return false }
                if predicate(value) { found = value }
                return found == nil
            }
        }
        return result.withLock { $0 }
    }
}

extension ThrowingFlow {
    /// Returns the first emitted value, then cancels the collection. Returns
    /// `nil` if the flow completes without emitting.
    ///
    /// An error the flow throws before its first value is rethrown. An error
    /// it throws after the value is taken, such as the `CancellationError`
    /// from its own teardown, is dropped. Throws `CancellationError` when the
    /// caller is cancelled before a value arrives.
    ///
    /// A flow that never emits and never completes keeps this suspended. Wrap
    /// the call in a timeout when the source may stay silent.
    public func first() async throws -> Element? {
        try await first(where: { _ in true })
    }

    /// Returns the first value matching `predicate`, then cancels the
    /// collection. Returns `nil` if the flow completes without a match.
    ///
    /// An error thrown by the flow or by `predicate` before a match is
    /// rethrown. Throws `CancellationError` when the caller is cancelled
    /// before a match.
    public func first(
        where predicate: @escaping @Sendable (Element) async throws -> Bool
    ) async throws -> Element? {
        let result = Mutex<Element?>(nil)
        try await collectUntilStopped { value in
            // A producer can emit again before it sees the cancellation.
            guard result.withLock({ $0 == nil }) else { return false }
            guard try await predicate(value) else { return true }
            result.withLock { found in
                if found == nil { found = value }
            }
            return false
        }
        guard let found = result.withLock({ $0 }) else {
            // A cancelled upstream can end without an error. That is not an
            // empty flow.
            try Task.checkCancellation()
            return nil
        }
        return found
    }
}

// MARK: - collectUntilStopped

extension Flow {
    /// Collects until `action` returns `false`, then cancels the upstream
    /// collection and waits for it to end. `action` can run again before the
    /// producer sees the cancellation, so it must ignore those late values.
    internal func collectUntilStopped(
        _ action: @escaping @Sendable (Element) async -> Bool
    ) async {
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { stop.finish() }
                await self.collect { value in
                    if await !action(value) { stop.finish() }
                }
            }
            for await _ in stopped {}
            group.cancelAll()
        }
    }
}

extension ThrowingFlow {
    /// Collects until `action` returns `false`, then cancels the upstream
    /// collection and waits for it to end. An error the upstream throws after
    /// the stop, such as `CancellationError`, is dropped. `action` can run
    /// again before the producer sees the cancellation, so it must ignore
    /// those late values.
    internal func collectUntilStopped(
        _ action: @escaping @Sendable (Element) async throws -> Bool
    ) async throws {
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        let didStop = Mutex(false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { stop.finish() }
                do {
                    try await self.collect { value in
                        if try await !action(value) {
                            didStop.withLock { $0 = true }
                            stop.finish()
                        }
                    }
                } catch where didStop.withLock({ $0 }) {}
            }
            for await _ in stopped {}
            group.cancelAll()
            try await group.waitForAll()
        }
    }
}

// MARK: - toArray

extension Flow {
    /// Collects all emitted values into an array. Suspends until the flow
    /// completes.
    public func toArray() async -> [Element] {
        let result = Mutex<[Element]>([])
        await self.collect { value in
            result.withLock { $0.append(value) }
        }
        return result.withLock { $0 }
    }
}

extension ThrowingFlow {
    /// Collects all emitted values into an array and rethrows any upstream error.
    public func toArray() async throws -> [Element] {
        let result = Mutex<[Element]>([])
        try await self.collect { value in
            result.withLock { $0.append(value) }
        }
        return result.withLock { $0 }
    }
}

// MARK: - reduce

extension Flow {
    /// Reduces all emitted values into a single result using `accumulator`.
    /// Returns `initialResult` if the flow emits nothing.
    public func reduce<Result: Sendable>(
        _ initialResult: Result,
        _ accumulator: @escaping @Sendable (Result, Element) -> Result
    ) async -> Result {
        let result = Mutex<Result>(initialResult)
        await self.collect { value in
            result.withLock { $0 = accumulator($0, value) }
        }
        return result.withLock { $0 }
    }
}

extension ThrowingFlow {
    /// Reduces all emitted values into a single result using `accumulator` and rethrows any error.
    public func reduce<Result: Sendable>(
        _ initialResult: Result,
        _ accumulator: @escaping @Sendable (Result, Element) async throws -> Result
    ) async throws -> Result {
        let result = Mutex<Result>(initialResult)
        try await self.collect { value in
            let current = result.withLock { $0 }
            let next = try await accumulator(current, value)
            result.withLock { $0 = next }
        }
        return result.withLock { $0 }
    }
}

// MARK: - exactlyOne

extension Flow {
    /// Returns the single emitted value. Throws if the flow emits zero
    /// values or more than one value.
    public func exactlyOne() async throws -> Element {
        let state = Mutex<(value: Element?, count: Int)>((nil, 0))
        await self.collect { value in
            state.withLock {
                $0.count += 1
                if $0.count == 1 { $0.value = value }
            }
        }
        let (value, count) = state.withLock { ($0.value, $0.count) }
        guard count == 1, let result = value else {
            throw ExactlyOneError(count: count)
        }
        return result
    }
}

extension ThrowingFlow {
    /// Returns the single emitted value, or throws `ExactlyOneError` or any upstream error.
    public func exactlyOne() async throws -> Element {
        let state = Mutex<(value: Element?, count: Int)>((nil, 0))
        try await self.collect { value in
            state.withLock {
                $0.count += 1
                if $0.count == 1 { $0.value = value }
            }
        }
        let (value, count) = state.withLock { ($0.value, $0.count) }
        guard count == 1, let result = value else {
            throw ExactlyOneError(count: count)
        }
        return result
    }
}

/// Error thrown by `exactlyOne()` when the flow emits zero or multiple values.
public struct ExactlyOneError: Error, Sendable {
    /// The number of values the flow actually emitted.
    public let count: Int
}

// MARK: - collectLatest

extension Flow {
    /// Collects this flow, cancelling the previous `action` invocation each
    /// time a new value arrives. Only the action for the most recent value
    /// runs to completion.
    ///
    /// ## Example: processing only the latest search result
    ///
    /// ```swift
    /// searchResults.collectLatest { results in
    ///     let rendered = await renderResults(results) // cancelled if new results arrive
    ///     await display(rendered)
    /// }
    /// ```
    public func collectLatest(
        _ action: @escaping @Sendable (Element) async -> Void
    ) async {
        let currentTask = Mutex<Task<Void, Never>?>(nil)
        await self.collect { value in
            currentTask.withLock { $0?.cancel() }
            let task = Task { await action(value) }
            currentTask.withLock { $0 = task }
        }
        await currentTask.withLock { $0 }?.value
    }
}

extension ThrowingFlow {
    /// Collects this throwing flow, cancelling any previous `action` when a new value arrives and rethrowing errors from upstream or the active action.
    public func collectLatest(
        _ action: @escaping @Sendable (Element) async throws -> Void
    ) async throws {
        try await flatMapLatest { value in
            ThrowingFlow<Never> { _ in
                try await action(value)
            }
        }.collect { _ in }
    }
}

// MARK: - last

extension Flow {
    /// Returns the final emitted value, or `nil` if the flow completes
    /// without emitting. Suspends until the flow completes.
    public func last() async -> Element? {
        let result = Mutex<Element?>(nil)
        await self.collect { value in
            result.withLock { $0 = value }
        }
        return result.withLock { $0 }
    }
}

extension ThrowingFlow {
    /// Returns the final emitted value, or `nil` if empty, rethrowing any upstream error.
    public func last() async throws -> Element? {
        let result = Mutex<Element?>(nil)
        try await self.collect { value in
            result.withLock { $0 = value }
        }
        return result.withLock { $0 }
    }
}

// MARK: - count

extension Flow {
    /// Returns how many values the flow emits before completing.
    public func count() async -> Int {
        let result = Mutex(0)
        await self.collect { _ in
            result.withLock { $0 += 1 }
        }
        return result.withLock { $0 }
    }
}

extension ThrowingFlow {
    /// Returns how many values the flow emits before completing and rethrows any upstream error.
    public func count() async throws -> Int {
        let result = Mutex(0)
        try await self.collect { _ in
            result.withLock { $0 += 1 }
        }
        return result.withLock { $0 }
    }
}

// MARK: - contains / allSatisfy

extension Flow {
    /// Returns whether any emitted value matches `predicate`.
    public func contains(
        where predicate: @escaping @Sendable (Element) -> Bool
    ) async -> Bool {
        await first(where: predicate) != nil
    }

    /// Returns whether every emitted value matches `predicate`. An empty
    /// flow satisfies any predicate.
    public func allSatisfy(
        _ predicate: @escaping @Sendable (Element) -> Bool
    ) async -> Bool {
        await first(where: { !predicate($0) }) == nil
    }
}

extension ThrowingFlow {
    /// Returns whether any emitted value matches `predicate`, cancelling upstream on the first match and rethrowing errors.
    public func contains(
        where predicate: @escaping @Sendable (Element) async throws -> Bool
    ) async throws -> Bool {
        try await first(where: predicate) != nil
    }

    /// Returns whether every emitted value matches `predicate`, cancelling upstream on the first mismatch and rethrowing errors.
    public func allSatisfy(
        _ predicate: @escaping @Sendable (Element) async throws -> Bool
    ) async throws -> Bool {
        try await first(where: { try await !predicate($0) }) == nil
    }
}
