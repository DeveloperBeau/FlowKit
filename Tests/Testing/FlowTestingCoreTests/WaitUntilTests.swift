import Testing
import FlowSharedModels
import FlowTestClock
import FlowTestSupport
@testable import FlowTestingCore

/// Runs a `waitUntil` whose condition never holds and reports, through
/// `finished`, when it returns. `started` fires on the first poll, which is
/// after the deadline has been fixed on the clock.
private func startNeverHoldingWait(
    timeout: Duration,
    clock: TestClock,
    started: Signal,
    finished: Signal
) -> Task<Void, Never> {
    Task {
        await waitUntil(timeout: timeout, clock: clock) {
            started.fire()
            return false
        }
        finished.fire()
    }
}

@Suite("waitUntil")
struct WaitUntilTests {
    @Test("Returns as soon as the condition holds")
    func returnsWhenConditionHolds() async {
        let clock = TestClock()
        let calls = Mutex(0)
        await waitUntil(clock: clock) { calls.withLock { $0 += 1; return $0 >= 3 } }
        #expect(calls.withLock { $0 } == 3)
        #expect(clock.now.offset == .zero)
    }

    @Test("A condition that never holds returns once the clock reaches the timeout")
    func neverHoldingConditionReturnsAtTheDeadline() async throws {
        let clock = TestClock()
        let started = Signal()
        let finished = Signal()
        let wait = startNeverHoldingWait(timeout: .seconds(5), clock: clock, started: started, finished: finished)

        try #require(await started.fires(safetyNet: .seconds(5)), "the wait never started polling")
        await clock.advance(by: .seconds(5) - .milliseconds(1))
        #expect(!finished.hasFired, "the wait gave up before the clock reached its timeout")

        await clock.advance(by: .milliseconds(1))
        await wait.value
        #expect(finished.hasFired)
    }

    @Test("A clock jump past the timeout is not treated as a stall")
    func clockJumpExpiresTheTimeout() async throws {
        let clock = TestClock()
        let started = Signal()
        let finished = Signal()
        let wait = startNeverHoldingWait(timeout: .seconds(5), clock: clock, started: started, finished: finished)

        try #require(await started.fires(safetyNet: .seconds(5)), "the wait never started polling")
        await clock.advance(by: .seconds(60))
        await wait.value
        #expect(finished.hasFired, "a jump of more than a second extended the deadline like a stall")
    }

    @Test("Keeps polling past the yield spins until the condition holds")
    func keepsPollingUntilTheConditionHolds() async {
        let clock = TestClock()
        let calls = Mutex(0)
        await waitUntil(timeout: .seconds(5), clock: clock) { calls.withLock { $0 += 1; return $0 >= 80 } }
        #expect(calls.withLock { $0 } == 80, "the wait returned before the condition held")
    }

    // The real-clock overload, kept as a deliberate real-time path so the
    // deprecated public entry point stays covered.
    @available(*, deprecated)
    private func legacyWaitUntil(
        timeout: Duration,
        _ condition: @Sendable () async -> Bool
    ) async {
        await waitUntil(timeout: timeout, condition)
    }

    @available(*, deprecated)
    @Test("The real-clock wait returns after its timeout when the condition never holds")
    func legacyNeverHoldingConditionReturns() async {
        let calls = Mutex(0)
        await legacyWaitUntil(timeout: .milliseconds(1)) { calls.withLock { $0 += 1 }; return false }
        #expect(calls.withLock { $0 } >= 1)
    }

    // The stall allowance, driven on a TestClock: advancing the clock inside
    // the condition stands in for a pass that came back late.
    @Test("A stall inside the wait does not use up the timeout")
    func stallDoesNotExpireTheTimeout() async {
        let clock = TestClock()
        let calls = Mutex(0)
        await waitUntil(.milliseconds(100), clock: clock, compensatingStalls: true) {
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { await clock.advance(by: .milliseconds(1500)) }
            return call >= 3
        }
        #expect(calls.withLock { $0 } == 3, "the wait gave up after the stall instead of polling on")
    }

    @Test(
        "A pass of a second or less is not credited as a stall",
        arguments: [Duration.milliseconds(500), .seconds(1)]
    )
    func shortStallExpiresTheTimeout(pass: Duration) async {
        let clock = TestClock()
        let calls = Mutex(0)
        await waitUntil(.milliseconds(100), clock: clock, compensatingStalls: true) {
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { await clock.advance(by: pass) }
            return call >= 2
        }
        let message: Comment = pass == .seconds(1)
            ? "a pass of exactly a second was credited as a stall"
            : "a pass under a second extended the deadline like a stall"
        #expect(calls.withLock { $0 } == 1, message)
    }

    @Test("The deadline stops extending once the stall is over, so the wait expires")
    func waitExpiresAfterAStall() async {
        let clock = TestClock()
        let calls = Mutex(0)
        let hitCap = Mutex(false)
        await waitUntil(.milliseconds(100), clock: clock, compensatingStalls: true) {
            let call = calls.withLock { $0 += 1; return $0 }
            // Cap: if the deadline keeps extending, end the wait here instead of hanging.
            if call > 50 { hitCap.withLock { $0 = true }; return true }
            await clock.advance(by: call == 1 ? .milliseconds(1500) : .milliseconds(50))
            return false
        }
        #expect(!hitCap.withLock { $0 }, "the wait never timed out after the stall")
        #expect(
            calls.withLock { $0 } == 3,
            "expected 3 polls: if more, the deadline kept extending after the stall, so the wait never expired"
        )
    }
}
