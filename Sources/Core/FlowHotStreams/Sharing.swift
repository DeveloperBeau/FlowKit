import Foundation
public import FlowCore
public import FlowSharedModels
internal import FlowOperators

extension Flow where Element: Equatable {
    /// Converts this cold flow into a hot `StateFlow` with the given initial
    /// value and sharing strategy, dropping consecutive equal values with `==`.
    ///
    /// The default strategy is `.whileSubscribed()` with a zero stop timeout,
    /// matching Kotlin's `WhileSubscribed()`: the upstream stops as soon as
    /// the last subscriber leaves. Pass an explicit
    /// `stopTimeout` (e.g. `.seconds(5)`) to survive brief resubscribe gaps.
    ///
    /// - Parameter clock: The clock the sharing strategy times its stop delay
    ///   against. Injectable so a test can drive `whileSubscribed`'s timeout
    ///   with virtual time.
    public func asStateFlow(
        initialValue: Element,
        strategy: SharingStrategy = .whileSubscribed(),
        clock: any Clock<Duration> = ContinuousClock()
    ) -> any StateFlow<Element> {
        asStateFlow(
            initialValue: initialValue,
            strategy: strategy,
            clock: clock,
            isEquivalent: { $0 == $1 }
        )
    }
}

extension Flow {
    /// Converts this cold flow into a hot `StateFlow` with the given initial
    /// value, sharing strategy, and optional equivalence check.
    public func asStateFlow(
        initialValue: Element,
        strategy: SharingStrategy = .whileSubscribed(),
        clock: any Clock<Duration> = ContinuousClock(),
        isEquivalent: @escaping @Sendable (Element, Element) -> Bool = { _, _ in false }
    ) -> any StateFlow<Element> {
        let state = MutableStateFlow(initialValue, isEquivalent: isEquivalent)
        let source = self
        // Holds the running upstream collection so `stop` can cancel it.
        // Without this the collection Task is orphaned and `whileSubscribed`
        // never actually stops the source.
        let upstream = Mutex<Task<Void, Never>?>(nil)

        let coordinator = SharingCoordinator(
            strategy: strategy,
            clock: clock,
            start: {
                let task = Task { await source.collect { value in state.send(value) } }
                upstream.withLock { previous in
                    previous?.cancel()
                    previous = task
                }
            },
            stop: {
                upstream.withLock { task in
                    task?.cancel()
                    task = nil
                }
            }
        )

        return CoordinatedStateFlow(
            inner: state,
            coordinator: coordinator
        )
    }
}

extension Flow {
    /// Converts this cold flow into a hot `SharedFlow` with the given replay
    /// buffer size and sharing strategy.
    ///
    /// The default strategy is `.whileSubscribed()` with a zero stop timeout,
    /// matching Kotlin's `WhileSubscribed()`: the upstream stops as soon as
    /// the last subscriber leaves. Pass an explicit
    /// `stopTimeout` (e.g. `.seconds(5)`) to survive brief resubscribe gaps.
    ///
    /// - Parameter clock: The clock the sharing strategy times its stop delay
    ///   against. Injectable so a test can drive `whileSubscribed`'s timeout
    ///   with virtual time.
    public func asSharedFlow(
        replay: Int = 0,
        strategy: SharingStrategy = .whileSubscribed(),
        clock: any Clock<Duration> = ContinuousClock()
    ) -> any SharedFlow<Element> {
        let shared = MutableSharedFlow<Element>(replay: replay)
        let source = self
        let upstream = Mutex<Task<Void, Never>?>(nil)
        // Cancelled upstream tasks that may still have an emit in flight. The
        // replay reset waits for them, so a late emit cannot refill the cache.
        let stopped = Mutex<[Task<Void, Never>]>([])

        let coordinator = SharingCoordinator(
            strategy: strategy,
            clock: clock,
            start: {
                let task = Task { await source.collect { value in await shared.emit(value) } }
                upstream.withLock { previous in
                    if let previous {
                        previous.cancel()
                        stopped.withLock { $0.append(previous) }
                    }
                    previous = task
                }
            },
            stop: {
                upstream.withLock { task in
                    if let task {
                        task.cancel()
                        stopped.withLock { $0.append(task) }
                    }
                    task = nil
                }
            },
            resetReplay: {
                let draining = stopped.withLock { tasks -> [Task<Void, Never>] in
                    defer { tasks.removeAll() }
                    return tasks
                }
                for task in draining { await task.value }
                await shared.resetReplayCache()
            }
        )

        return CoordinatedSharedFlow(
            inner: shared,
            coordinator: coordinator
        )
    }
}

// MARK: - Internal coordinated wrappers

private final class CoordinatedStateFlow<Element: Sendable>: StateFlow, Sendable {
    private let inner: MutableStateFlow<Element>
    private let coordinator: SharingCoordinator
    private let activated = Mutex(false)

    init(inner: MutableStateFlow<Element>, coordinator: SharingCoordinator) {
        self.inner = inner
        self.coordinator = coordinator
        // Activate immediately so eager strategies start upstream at creation time.
        Task { await coordinator.activate() }
    }

    var value: Element { inner.value }

    func asFlow() -> Flow<Element> {
        Flow<Element> { [weak self] collector in
            guard let self else { return }
            await self.ensureActivated()
            await self.coordinator.subscriberDidAppear()
            defer {
                Task { [weak self] in
                    await self?.coordinator.subscriberDidDisappear()
                }
            }
            await self.inner.asFlow().collect { value in
                await collector.emit(value)
            }
        }
    }

    private func ensureActivated() async {
        let firstActivation = activated.withLock { flag -> Bool in
            if flag { return false }
            flag = true
            return true
        }
        if firstActivation { await coordinator.activate() }
    }
}

private actor CoordinatedSharedFlow<Element: Sendable>: SharedFlow, SubscribingSharedFlow, SubscriberCountWaiting {
    private let inner: MutableSharedFlow<Element>
    private let coordinator: SharingCoordinator
    private var activated: Bool = false

    init(inner: MutableSharedFlow<Element>, coordinator: SharingCoordinator) {
        self.inner = inner
        self.coordinator = coordinator
        // Activate immediately so eager strategies start upstream at creation time.
        Task { await coordinator.activate() }
    }

    var subscriptionCount: Int {
        get async { await inner.subscriptionCount }
    }

    func waitForSubscribers(_ count: Int) async throws {
        try await inner.waitForSubscribers(count)
    }

    func waitForSubscribers(atMost count: Int) async throws {
        try await inner.waitForSubscribers(atMost: count)
    }

    nonisolated func asFlow() -> Flow<Element> {
        asFlow(onSubscription: { _ in })
    }

    nonisolated func asFlow(
        onSubscription action: @escaping @Sendable (Collector<Element>) async -> Void
    ) -> Flow<Element> {
        Flow<Element> { [weak self] collector in
            guard let self else { return }
            await self.ensureActivated()
            // Count the subscriber and wait out a running reset, register it
            // with the replay pending, and only then start the upstream. The
            // upstream's first emit hands the kept replay to the registered
            // subscriber before its own value, so it cannot evict the replay
            // first.
            await self.coordinator.subscriberWillAttach()
            let values = self.inner.subscribed()
            await self.coordinator.subscriberDidAttach()
            await action(collector)
            await values.collect { value in
                await collector.emit(value)
            }
            // Awaited, not deferred to a task, so a zero replayExpiration has
            // cleared the replay before this collection returns.
            await self.coordinator.subscriberDidDisappear()
        }
    }

    private func ensureActivated() async {
        guard !activated else { return }
        activated = true
        await coordinator.activate()
    }
}

// MARK: - ThrowingFlow sharing

extension ThrowingFlow where Element: Equatable {
    /// Converts this throwing flow into a hot `ThrowingStateFlow`, dropping consecutive equal values with `==` and rethrowing any upstream failure to all current and future collectors.
    public func asStateFlow(
        initialValue: Element,
        strategy: SharingStrategy = .whileSubscribed(),
        clock: any Clock<Duration> = ContinuousClock()
    ) -> any ThrowingStateFlow<Element> {
        asStateFlow(
            initialValue: initialValue,
            strategy: strategy,
            clock: clock,
            isEquivalent: { $0 == $1 }
        )
    }
}

extension ThrowingFlow {
    /// Converts this throwing flow into a hot `ThrowingStateFlow` with an optional equivalence check, rethrowing any upstream failure to all current and future collectors.
    public func asStateFlow(
        initialValue: Element,
        strategy: SharingStrategy = .whileSubscribed(),
        clock: any Clock<Duration> = ContinuousClock(),
        isEquivalent: @escaping @Sendable (Element, Element) -> Bool = { _, _ in false }
    ) -> any ThrowingStateFlow<Element> {
        let state = MutableStateFlow(initialValue, isEquivalent: isEquivalent)
        let source = self
        let upstream = Mutex<Task<Void, Never>?>(nil)
        let failure = Mutex<(any Error)?>(nil)

        let coordinator = SharingCoordinator(
            strategy: strategy,
            clock: clock,
            start: {
                guard failure.withLock({ $0 == nil }) else { return }
                let task = Task {
                    do {
                        try await source.collect { value in
                            state.send(value)
                        }
                    } catch {
                        if !Task.isCancelled {
                            failure.withLock { stored in
                                if stored == nil { stored = error }
                            }
                            state.close()
                        }
                    }
                }
                upstream.withLock { previous in
                    previous?.cancel()
                    previous = task
                }
            },
            stop: {
                upstream.withLock { task in
                    task?.cancel()
                    task = nil
                }
            }
        )

        return CoordinatedThrowingStateFlow(
            inner: state,
            failure: failure,
            coordinator: coordinator
        )
    }

    /// Converts this throwing flow into a hot `ThrowingSharedFlow`, rethrowing any upstream failure to all current and future collectors.
    public func asSharedFlow(
        replay: Int = 0,
        strategy: SharingStrategy = .whileSubscribed(),
        clock: any Clock<Duration> = ContinuousClock()
    ) -> any ThrowingSharedFlow<Element> {
        let shared = MutableSharedFlow<Element>(replay: replay)
        let source = self
        let upstream = Mutex<Task<Void, Never>?>(nil)
        let stopped = Mutex<[Task<Void, Never>]>([])
        let failure = Mutex<(any Error)?>(nil)

        let coordinator = SharingCoordinator(
            strategy: strategy,
            clock: clock,
            start: {
                guard failure.withLock({ $0 == nil }) else { return }
                let task = Task {
                    do {
                        try await source.collect { value in
                            await shared.emit(value)
                        }
                    } catch {
                        if !Task.isCancelled {
                            failure.withLock { stored in
                                if stored == nil { stored = error }
                            }
                            await shared.close()
                        }
                    }
                }
                upstream.withLock { previous in
                    if let previous {
                        previous.cancel()
                        stopped.withLock { $0.append(previous) }
                    }
                    previous = task
                }
            },
            stop: {
                upstream.withLock { task in
                    if let task {
                        task.cancel()
                        stopped.withLock { $0.append(task) }
                    }
                    task = nil
                }
            },
            resetReplay: {
                let draining = stopped.withLock { tasks -> [Task<Void, Never>] in
                    defer { tasks.removeAll() }
                    return tasks
                }
                for task in draining { await task.value }
                await shared.resetReplayCache()
            }
        )

        return CoordinatedThrowingSharedFlow(
            inner: shared,
            failure: failure,
            coordinator: coordinator
        )
    }
}

private final class CoordinatedThrowingStateFlow<Element: Sendable>: ThrowingStateFlow, Sendable {
    private let inner: MutableStateFlow<Element>
    private let failure: Mutex<(any Error)?>
    private let coordinator: SharingCoordinator
    private let activated = Mutex(false)

    init(
        inner: MutableStateFlow<Element>,
        failure: Mutex<(any Error)?>,
        coordinator: SharingCoordinator
    ) {
        self.inner = inner
        self.failure = failure
        self.coordinator = coordinator
        Task { await coordinator.activate() }
    }

    var value: Element { inner.value }

    func asThrowingFlow() -> ThrowingFlow<Element> {
        ThrowingFlow<Element> { [weak self] collector in
            guard let self else { return }
            if let error = self.failure.withLock({ $0 }) {
                throw error
            }
            await self.ensureActivated()
            await self.coordinator.subscriberDidAppear()
            defer {
                Task { [weak self] in
                    await self?.coordinator.subscriberDidDisappear()
                }
            }
            let values = self.inner.subscribed()
            for await value in values.asAsyncStream() {
                try await collector.emit(value)
                if Task.isCancelled { break }
            }
            if let error = self.failure.withLock({ $0 }), !Task.isCancelled {
                throw error
            }
        }
    }

    private func ensureActivated() async {
        let firstActivation = activated.withLock { flag -> Bool in
            if flag { return false }
            flag = true
            return true
        }
        if firstActivation { await coordinator.activate() }
    }
}

private actor CoordinatedThrowingSharedFlow<Element: Sendable>: ThrowingSharedFlow, SubscriberCountWaiting {
    private let inner: MutableSharedFlow<Element>
    private let failure: Mutex<(any Error)?>
    private let coordinator: SharingCoordinator
    private var activated: Bool = false

    init(
        inner: MutableSharedFlow<Element>,
        failure: Mutex<(any Error)?>,
        coordinator: SharingCoordinator
    ) {
        self.inner = inner
        self.failure = failure
        self.coordinator = coordinator
        Task { await coordinator.activate() }
    }

    var subscriptionCount: Int {
        get async { await inner.subscriptionCount }
    }

    func waitForSubscribers(_ count: Int) async throws {
        try await inner.waitForSubscribers(count)
    }

    func waitForSubscribers(atMost count: Int) async throws {
        try await inner.waitForSubscribers(atMost: count)
    }

    nonisolated func asThrowingFlow() -> ThrowingFlow<Element> {
        ThrowingFlow<Element> { [weak self] collector in
            guard let self else { return }
            if let error = self.failure.withLock({ $0 }) {
                throw error
            }
            await self.ensureActivated()
            await self.coordinator.subscriberWillAttach()
            let values = self.inner.subscribed()
            await self.coordinator.subscriberDidAttach()
            defer {
                Task { [weak self] in
                    await self?.coordinator.subscriberDidDisappear()
                }
            }
            for await value in values.asAsyncStream() {
                try await collector.emit(value)
                if Task.isCancelled { break }
            }
            if let error = self.failure.withLock({ $0 }), !Task.isCancelled {
                throw error
            }
        }
    }

    private func ensureActivated() async {
        guard !activated else { return }
        activated = true
        await coordinator.activate()
    }
}
