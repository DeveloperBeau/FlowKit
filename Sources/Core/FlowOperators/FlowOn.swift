public import FlowCore

// MARK: - flowOn

extension Flow {
    /// Runs the upstream flow on `executor` while emitting values downstream on the collector's context.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    public func flowOn(_ executor: some TaskExecutor) -> Flow<Element> {
        Flow<Element> { downstream in
            let (stream, continuation) = AsyncStream<Element>.makeStream()
            await withTaskGroup(of: Void.self) { group in
                group.addTask(executorPreference: executor) {
                    defer { continuation.finish() }
                    await self.collect { value in
                        continuation.yield(value)
                    }
                }
                for await value in stream {
                    await downstream.emit(value)
                    if Task.isCancelled { break }
                }
                group.cancelAll()
            }
        }
    }

    /// Runs the upstream flow at `priority` while emitting values downstream on the collector's context.
    public func flowOn(priority: TaskPriority) -> Flow<Element> {
        Flow<Element> { downstream in
            let (stream, continuation) = AsyncStream<Element>.makeStream()
            // Detached so a higher-priority collector does not escalate the
            // upstream priority while streaming through the channel.
            let upstreamTask = Task.detached(priority: priority) {
                defer { continuation.finish() }
                await self.collect { value in
                    continuation.yield(value)
                }
            }
            await withTaskCancellationHandler {
                for await value in stream {
                    await downstream.emit(value)
                    if Task.isCancelled { break }
                }
            } onCancel: {
                upstreamTask.cancel()
            }
            upstreamTask.cancel()
            await upstreamTask.value
        }
    }
}

extension ThrowingFlow {
    /// Runs the upstream throwing flow on `executor` while emitting values and errors downstream on the collector's context.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    public func flowOn(_ executor: some TaskExecutor) -> ThrowingFlow<Element> {
        ThrowingFlow<Element> { downstream in
            let (stream, continuation) = AsyncStream<FlowOnEvent<Element>>.makeStream()
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask(executorPreference: executor) {
                    defer { continuation.finish() }
                    do {
                        try await self.collect { value in
                            try Task.checkCancellation()
                            continuation.yield(.value(value))
                        }
                    } catch {
                        if !Task.isCancelled {
                            continuation.yield(.failure(error))
                        }
                    }
                }
                defer { group.cancelAll() }
                for await event in stream {
                    switch event {
                    case .value(let value):
                        try await downstream.emit(value)
                    case .failure(let error):
                        throw error
                    }
                    if Task.isCancelled { break }
                }
            }
        }
    }

    /// Runs the upstream throwing flow at `priority` while emitting values and errors downstream on the collector's context.
    public func flowOn(priority: TaskPriority) -> ThrowingFlow<Element> {
        ThrowingFlow<Element> { downstream in
            let (stream, continuation) = AsyncStream<FlowOnEvent<Element>>.makeStream()
            // Detached so a higher-priority collector does not escalate the
            // upstream priority while streaming through the channel.
            let upstreamTask = Task.detached(priority: priority) {
                defer { continuation.finish() }
                do {
                    try await self.collect { value in
                        try Task.checkCancellation()
                        continuation.yield(.value(value))
                    }
                } catch {
                    if !Task.isCancelled {
                        continuation.yield(.failure(error))
                    }
                }
            }
            do {
                try await withTaskCancellationHandler {
                    for await event in stream {
                        switch event {
                        case .value(let value):
                            try await downstream.emit(value)
                        case .failure(let error):
                            throw error
                        }
                        if Task.isCancelled { break }
                    }
                } onCancel: {
                    upstreamTask.cancel()
                }
                upstreamTask.cancel()
                await upstreamTask.value
            } catch {
                upstreamTask.cancel()
                await upstreamTask.value
                throw error
            }
        }
    }
}

private enum FlowOnEvent<Element: Sendable>: Sendable {
    case value(Element)
    case failure(any Error)
}
