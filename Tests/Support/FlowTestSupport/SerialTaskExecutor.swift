import Dispatch

/// Runs every job on one FIFO queue, so tasks that prefer it never run in
/// parallel and run in the order they were made ready.
///
/// Child tasks inherit the preference, so the children of an operator's task
/// group start in the order they were added and each runs a whole turn before
/// the next one starts. Older runtimes do not retain a task's executor
/// preference, so a test keeps the executor alive while its task runs.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
package final class SerialTaskExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "FlowTestSupport.SerialTaskExecutor")

    package init() {}

    package func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
