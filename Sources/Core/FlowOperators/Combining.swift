public import FlowCore
internal import AsyncAlgorithms

// MARK: - zip

extension Flow {
    /// Pairs each element from this flow with the corresponding element from
    /// `other`, emitting tuples. Completes when either flow completes.
    /// Matches `Sequence.zip` semantics: positional pairing, not combinatorial.
    ///
    /// ## Example: pairing questions with answers
    ///
    /// ```swift
    /// let qa: Flow<(Question, Answer)> = questions.zip(answers)
    /// ```
    public func zip<U: Sendable>(
        _ other: Flow<U>
    ) -> Flow<(Element, U)> {
        Flow<(Element, U)> { downstream in
            let stream1 = self.asAsyncStream()
            let stream2 = other.asAsyncStream()
            for await (a, b) in AsyncAlgorithms.zip(stream1, stream2) {
                await downstream.emit((a, b))
                if Task.isCancelled { break }
            }
        }
    }

    /// Pairs each element with the corresponding element from `other` and
    /// applies `transform` to each pair.
    public func zip<U: Sendable, R: Sendable>(
        _ other: Flow<U>,
        _ transform: @escaping @Sendable (Element, U) async -> R
    ) -> Flow<R> {
        Flow<R> { downstream in
            let stream1 = self.asAsyncStream()
            let stream2 = other.asAsyncStream()
            for await (a, b) in AsyncAlgorithms.zip(stream1, stream2) {
                let result = await transform(a, b)
                await downstream.emit(result)
                if Task.isCancelled { break }
            }
        }
    }
}

extension ThrowingFlow {
    /// Pairs each element from this throwing flow with the corresponding
    /// element from `other`, emitting tuples. Uses `asAsyncThrowingStream()`
    /// to bridge both flows. Completes when either flow completes; propagates
    /// errors from either side.
    public func zip<U: Sendable>(
        _ other: ThrowingFlow<U>
    ) -> ThrowingFlow<(Element, U)> {
        ThrowingFlow<(Element, U)> { downstream in
            let stream1 = self.asAsyncThrowingStream()
            let stream2 = other.asAsyncThrowingStream()
            for try await (a, b) in AsyncAlgorithms.zip(stream1, stream2) {
                try await downstream.emit((a, b))
                if Task.isCancelled { break }
            }
        }
    }
}

// MARK: - combineLatest

extension Flow {
    /// Combines this flow with `other`, emitting a tuple of the latest values
    /// whenever either flow emits. No values are emitted until both flows have
    /// emitted at least once. Completes when both flows complete.
    ///
    /// ## Example: form validation
    ///
    /// ```swift
    /// let isValid: Flow<Bool> = username.combineLatest(password) { user, pass in
    ///     !user.isEmpty && pass.count >= 8
    /// }
    /// ```
    public func combineLatest<U: Sendable>(
        _ other: Flow<U>
    ) -> Flow<(Element, U)> {
        Flow<(Element, U)> { downstream in
            let stream1 = self.asAsyncStream()
            let stream2 = other.asAsyncStream()
            for await (a, b) in AsyncAlgorithms.combineLatest(stream1, stream2) {
                await downstream.emit((a, b))
                if Task.isCancelled { break }
            }
        }
    }

    /// Combines this flow with `other` and applies `transform` to each
    /// latest-value pair.
    public func combineLatest<U: Sendable, R: Sendable>(
        _ other: Flow<U>,
        _ transform: @escaping @Sendable (Element, U) async -> R
    ) -> Flow<R> {
        Flow<R> { downstream in
            let stream1 = self.asAsyncStream()
            let stream2 = other.asAsyncStream()
            for await (a, b) in AsyncAlgorithms.combineLatest(stream1, stream2) {
                let result = await transform(a, b)
                await downstream.emit(result)
                if Task.isCancelled { break }
            }
        }
    }
}

extension ThrowingFlow {
    /// Combines this throwing flow with `other`, emitting a tuple of the
    /// latest values whenever either flow emits. Errors from either side
    /// propagate downstream. Uses `asAsyncThrowingStream()` for bridging.
    public func combineLatest<U: Sendable>(
        _ other: ThrowingFlow<U>
    ) -> ThrowingFlow<(Element, U)> {
        ThrowingFlow<(Element, U)> { downstream in
            let stream1 = self.asAsyncThrowingStream()
            let stream2 = other.asAsyncThrowingStream()
            for try await (a, b) in AsyncAlgorithms.combineLatest(stream1, stream2) {
                try await downstream.emit((a, b))
                if Task.isCancelled { break }
            }
        }
    }
}

// MARK: - merge

extension Flow {
    /// Merges emissions from multiple flows into a single flow. Values
    /// interleave based on emission timing. Completes when all input flows
    /// complete.
    ///
    /// ## Example: combining multiple event sources
    ///
    /// ```swift
    /// let allEvents: Flow<AppEvent> = Flow.merge(
    ///     networkEvents,
    ///     userInputEvents,
    ///     timerEvents
    /// )
    /// ```
    public static func merge(_ flows: Flow<Element>...) -> Flow<Element> {
        merge(flows)
    }

    /// Merges an array of flows into a single flow.
    public static func merge(_ flows: [Flow<Element>]) -> Flow<Element> {
        Flow<Element> { downstream in
            await withTaskGroup(of: Void.self) { group in
                for flow in flows {
                    group.addTask {
                        await flow.collect { value in
                            await downstream.emit(value)
                        }
                    }
                }
            }
        }
    }
}

extension ThrowingFlow {
    /// Merges emissions from multiple throwing flows into a single flow.
    /// Values interleave based on emission timing. The first error thrown
    /// by any flow propagates downstream. Completes when all input flows
    /// complete.
    public static func merge(_ flows: ThrowingFlow<Element>...) -> ThrowingFlow<Element> {
        merge(flows)
    }

    /// Merges an array of throwing flows into a single throwing flow.
    public static func merge(_ flows: [ThrowingFlow<Element>]) -> ThrowingFlow<Element> {
        ThrowingFlow<Element> { downstream in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for flow in flows {
                    group.addTask {
                        try await flow.collect { value in
                            // A cancelled sibling must not deliver after the first failure.
                            try Task.checkCancellation()
                            try await downstream.emit(value)
                        }
                    }
                }
                for try await _ in group {}
            }
        }
    }
}

// MARK: - combineLatest (higher arity)

extension Flow {
    /// Combines three flows, emitting the latest triple whenever any of them
    /// emits. Emission starts once every flow has produced a value.
    public func combineLatest<U: Sendable, V: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>
    ) -> Flow<(Element, U, V)> {
        Flow<(Element, U, V)> { downstream in
            let stream1 = self.asAsyncStream()
            let stream2 = second.asAsyncStream()
            let stream3 = third.asAsyncStream()
            for await (a, b, c) in AsyncAlgorithms.combineLatest(stream1, stream2, stream3) {
                await downstream.emit((a, b, c))
                if Task.isCancelled { break }
            }
        }
    }

    /// Combines three flows and applies `transform` to each latest triple.
    public func combineLatest<U: Sendable, V: Sendable, R: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ transform: @escaping @Sendable (Element, U, V) async -> R
    ) -> Flow<R> {
        combineLatest(second, third).map { await transform($0.0, $0.1, $0.2) }
    }

    /// Combines four flows, emitting the latest tuple whenever any of them
    /// emits. Emission starts once every flow has produced a value.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ fourth: Flow<W>
    ) -> Flow<(Element, U, V, W)> {
        combineLatest(second, third)
            .combineLatest(fourth) { triple, d in
                (triple.0, triple.1, triple.2, d)
            }
    }

    /// Combines four flows and applies `transform` to each latest tuple.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, R: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ fourth: Flow<W>,
        _ transform: @escaping @Sendable (Element, U, V, W) async -> R
    ) -> Flow<R> {
        combineLatest(second, third, fourth).map { await transform($0.0, $0.1, $0.2, $0.3) }
    }

    /// Combines five flows, emitting the latest tuple whenever any of them
    /// emits. Emission starts once every flow has produced a value.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ fourth: Flow<W>,
        _ fifth: Flow<X>
    ) -> Flow<(Element, U, V, W, X)> {
        combineLatest(second, third)
            .combineLatest(fourth, fifth) { triple, d, e in
                (triple.0, triple.1, triple.2, d, e)
            }
    }

    /// Combines five flows and applies `transform` to each latest tuple.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable, R: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ fourth: Flow<W>,
        _ fifth: Flow<X>,
        _ transform: @escaping @Sendable (Element, U, V, W, X) async -> R
    ) -> Flow<R> {
        combineLatest(second, third, fourth, fifth).map { await transform($0.0, $0.1, $0.2, $0.3, $0.4) }
    }

    /// Combines six flows, emitting the latest tuple whenever any of them
    /// emits. Emission starts once every flow has produced a value.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable, Y: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ fourth: Flow<W>,
        _ fifth: Flow<X>,
        _ sixth: Flow<Y>
    ) -> Flow<(Element, U, V, W, X, Y)> {
        combineLatest(second, third)
            .combineLatest(fourth.combineLatest(fifth, sixth)) { triple, rest in
                (triple.0, triple.1, triple.2, rest.0, rest.1, rest.2)
            }
    }

    /// Combines six flows and applies `transform` to each latest tuple.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable, Y: Sendable, R: Sendable>(
        _ second: Flow<U>,
        _ third: Flow<V>,
        _ fourth: Flow<W>,
        _ fifth: Flow<X>,
        _ sixth: Flow<Y>,
        _ transform: @escaping @Sendable (Element, U, V, W, X, Y) async -> R
    ) -> Flow<R> {
        combineLatest(second, third, fourth, fifth, sixth)
            .map { await transform($0.0, $0.1, $0.2, $0.3, $0.4, $0.5) }
    }
}

extension ThrowingFlow {
    /// Combines three throwing flows, emitting the latest triple whenever any
    /// of them emits. Errors from any side propagate downstream.
    public func combineLatest<U: Sendable, V: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>
    ) -> ThrowingFlow<(Element, U, V)> {
        ThrowingFlow<(Element, U, V)> { downstream in
            let stream1 = self.asAsyncThrowingStream()
            let stream2 = second.asAsyncThrowingStream()
            let stream3 = third.asAsyncThrowingStream()
            for try await (a, b, c) in AsyncAlgorithms.combineLatest(stream1, stream2, stream3) {
                try await downstream.emit((a, b, c))
                if Task.isCancelled { break }
            }
        }
    }

    /// Combines three throwing flows and applies `transform` to each latest
    /// triple.
    public func combineLatest<U: Sendable, V: Sendable, R: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ transform: @escaping @Sendable (Element, U, V) async throws -> R
    ) -> ThrowingFlow<R> {
        combineLatest(second, third).map { try await transform($0.0, $0.1, $0.2) }
    }

    /// Combines four throwing flows, emitting the latest tuple whenever any
    /// of them emits. Errors from any side propagate downstream.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ fourth: ThrowingFlow<W>
    ) -> ThrowingFlow<(Element, U, V, W)> {
        combineLatest(second, third)
            .combineLatest(fourth)
            .map { nested in (nested.0.0, nested.0.1, nested.0.2, nested.1) }
    }

    /// Combines four throwing flows and applies `transform` to each latest
    /// tuple.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, R: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ fourth: ThrowingFlow<W>,
        _ transform: @escaping @Sendable (Element, U, V, W) async throws -> R
    ) -> ThrowingFlow<R> {
        combineLatest(second, third, fourth)
            .map { try await transform($0.0, $0.1, $0.2, $0.3) }
    }

    /// Combines five throwing flows, emitting the latest tuple whenever any
    /// of them emits. Errors from any side propagate downstream.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ fourth: ThrowingFlow<W>,
        _ fifth: ThrowingFlow<X>
    ) -> ThrowingFlow<(Element, U, V, W, X)> {
        combineLatest(second, third)
            .combineLatest(fourth, fifth)
            .map { nested in (nested.0.0, nested.0.1, nested.0.2, nested.1, nested.2) }
    }

    /// Combines five throwing flows and applies `transform` to each latest
    /// tuple.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable, R: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ fourth: ThrowingFlow<W>,
        _ fifth: ThrowingFlow<X>,
        _ transform: @escaping @Sendable (Element, U, V, W, X) async throws -> R
    ) -> ThrowingFlow<R> {
        combineLatest(second, third, fourth, fifth)
            .map { try await transform($0.0, $0.1, $0.2, $0.3, $0.4) }
    }

    /// Combines six throwing flows, emitting the latest tuple whenever any of
    /// them emits. Errors from any side propagate downstream.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable, Y: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ fourth: ThrowingFlow<W>,
        _ fifth: ThrowingFlow<X>,
        _ sixth: ThrowingFlow<Y>
    ) -> ThrowingFlow<(Element, U, V, W, X, Y)> {
        combineLatest(second, third)
            .combineLatest(fourth.combineLatest(fifth, sixth))
            .map { nested in (nested.0.0, nested.0.1, nested.0.2, nested.1.0, nested.1.1, nested.1.2) }
    }

    /// Combines six throwing flows and applies `transform` to each latest
    /// tuple.
    public func combineLatest<U: Sendable, V: Sendable, W: Sendable, X: Sendable, Y: Sendable, R: Sendable>(
        _ second: ThrowingFlow<U>,
        _ third: ThrowingFlow<V>,
        _ fourth: ThrowingFlow<W>,
        _ fifth: ThrowingFlow<X>,
        _ sixth: ThrowingFlow<Y>,
        _ transform: @escaping @Sendable (Element, U, V, W, X, Y) async throws -> R
    ) -> ThrowingFlow<R> {
        combineLatest(second, third, fourth, fifth, sixth)
            .map { try await transform($0.0, $0.1, $0.2, $0.3, $0.4, $0.5) }
    }
}

// MARK: - combineLatest (array)

extension Flow {
    /// Combines an array of flows of any length, emitting an array of the latest values in index order once every flow has emitted.
    public static func combineLatest<T: Sendable>(
        _ flows: [Flow<T>]
    ) -> Flow<[T]> where Element == [T] {
        Flow<[T]> { downstream in
            guard !flows.isEmpty else { return }
            let (stream, continuation) = AsyncStream<[T]>.makeStream()
            let state = CombineLatestArrayState<T>(count: flows.count, continuation: continuation)

            await withTaskGroup(of: Bool.self) { group in
                for (index, flow) in flows.enumerated() {
                    group.addTask {
                        await flow.collect { value in
                            await state.update(index: index, value: value)
                        }
                        return await state.completed(index: index)
                    }
                }
                group.addTask {
                    for await snapshot in stream {
                        await downstream.emit(snapshot)
                        if Task.isCancelled { break }
                    }
                    return false
                }
                for await endedEmpty in group {
                    if endedEmpty {
                        group.cancelAll()
                    }
                }
            }
        }
    }

    /// Combines an array of flows of any length and applies `transform` to each latest snapshot.
    public static func combineLatest<T: Sendable>(
        _ flows: [Flow<T>],
        _ transform: @escaping @Sendable ([T]) async -> Element
    ) -> Flow<Element> {
        Flow<[T]>.combineLatest(flows).map(transform)
    }
}

extension ThrowingFlow {
    /// Combines an array of throwing flows of any length, emitting an array of the latest values once every flow has emitted and rethrowing the first error.
    public static func combineLatest<T: Sendable>(
        _ flows: [ThrowingFlow<T>]
    ) -> ThrowingFlow<[T]> where Element == [T] {
        ThrowingFlow<[T]> { downstream in
            guard !flows.isEmpty else { return }
            let (stream, continuation) = AsyncStream<[T]>.makeStream()
            let state = CombineLatestArrayState<T>(count: flows.count, continuation: continuation)

            try await withThrowingTaskGroup(of: Bool.self) { group in
                for (index, flow) in flows.enumerated() {
                    group.addTask {
                        var completedNormally = false
                        defer {
                            if !completedNormally {
                                continuation.finish()
                            }
                        }
                        try await flow.collect { value in
                            try Task.checkCancellation()
                            await state.update(index: index, value: value)
                        }
                        completedNormally = true
                        return await state.completed(index: index)
                    }
                }
                group.addTask {
                    defer { continuation.finish() }
                    for await snapshot in stream {
                        try await downstream.emit(snapshot)
                        if Task.isCancelled { break }
                    }
                    return false
                }
                for try await endedEmpty in group {
                    if endedEmpty {
                        group.cancelAll()
                    }
                }
            }
        }
    }

    /// Combines an array of throwing flows of any length and applies `transform` to each latest snapshot.
    public static func combineLatest<T: Sendable>(
        _ flows: [ThrowingFlow<T>],
        _ transform: @escaping @Sendable ([T]) async throws -> Element
    ) -> ThrowingFlow<Element> {
        ThrowingFlow<[T]>.combineLatest(flows).map(transform)
    }
}

private actor CombineLatestArrayState<T: Sendable> {
    private var latest: [T?]
    private var remaining: Int
    private var populated = 0
    private let continuation: AsyncStream<[T]>.Continuation

    init(count: Int, continuation: AsyncStream<[T]>.Continuation) {
        self.latest = Array(repeating: nil, count: count)
        self.remaining = count
        self.continuation = continuation
    }

    func update(index: Int, value: T) {
        if latest[index] == nil {
            populated += 1
        }
        latest[index] = value
        if populated == latest.count {
            let snapshot = latest.compactMap { $0 }
            continuation.yield(snapshot)
        }
    }

    func completed(index: Int) -> Bool {
        remaining -= 1
        if latest[index] == nil || remaining == 0 {
            continuation.finish()
            return latest[index] == nil
        }
        return false
    }
}
