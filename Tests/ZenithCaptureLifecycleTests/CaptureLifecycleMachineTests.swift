import Foundation
import Testing
@testable import ZenithCaptureLifecycle

@Test("stale attempts cannot mutate or settle a newer attempt")
func staleAttemptCannotMutateNewAttempt() {
    var machine = CaptureLifecycleMachine()
    let old = CaptureAttemptToken(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
    let current = CaptureAttemptToken(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)

    #expect(machine.begin(old))
    #expect(machine.requestTerminal(.discard, for: old))
    #expect(machine.state == .stopping)
    #expect(machine.settle(.complete, for: old))
    #expect(machine.state == .idle)

    #expect(machine.begin(current))
    #expect(!machine.sourcesStarted(for: old))
    #expect(!machine.requestTerminal(.discard, for: old))
    #expect(!machine.settle(.complete, for: old))
    #expect(machine.owns(current))
    #expect(machine.state == .starting)
}

@Test("the first terminal intent wins across stop and source-failure races")
func firstTerminalIntentWins() {
    var machine = CaptureLifecycleMachine()
    let token = CaptureAttemptToken()

    #expect(machine.begin(token))
    #expect(machine.sourcesStarted(for: token))
    #expect(machine.requestTerminal(.save, for: token))
    #expect(!machine.requestTerminal(.discard, for: token))
    #expect(machine.terminalIntent == .save)
    #expect(machine.state == .stopping)
}

@Test("termination during startup cannot return idle before cleanup settles")
func startupDiscardRequiresSettlement() {
    var machine = CaptureLifecycleMachine()
    let token = CaptureAttemptToken()

    #expect(machine.begin(token))
    #expect(machine.requestTerminal(.discard, for: token))
    #expect(machine.state == .stopping)
    #expect(!machine.sourcesStarted(for: token))
    #expect(machine.owns(token))
    #expect(machine.settle(.complete, for: token))
    #expect(machine.state == .idle)
    #expect(machine.attempt == nil)
}

@Test("an incomplete terminal operation remains owned and blocks reuse")
func incompleteSettlementBlocksNewAttempt() {
    var machine = CaptureLifecycleMachine()
    let token = CaptureAttemptToken()
    let replacement = CaptureAttemptToken()

    #expect(machine.begin(token))
    #expect(machine.sourcesStarted(for: token))
    #expect(machine.requestTerminal(.save, for: token))
    #expect(machine.settle(.incomplete, for: token))
    #expect(machine.state == .incomplete)
    #expect(machine.owns(token))
    #expect(!machine.begin(replacement))
    #expect(!machine.settle(.complete, for: replacement))
}

@Test("a non-owner cannot forge source readiness")
func sourceReadinessIsAttemptBound() {
    var machine = CaptureLifecycleMachine()
    let owner = CaptureAttemptToken()
    let stale = CaptureAttemptToken()

    #expect(machine.begin(owner))
    #expect(!machine.sourcesStarted(for: stale))
    #expect(machine.state == .starting)
    #expect(machine.sourcesStarted(for: owner))
    #expect(machine.state == .recording)
}

@Test("stream stop failure remains active, visible, owned, and retryable")
func streamStopFailureIsRetryableAndVisible() async {
    actor FailOnceStopper {
        enum Failure: Error { case injected }
        var attempts = 0

        func stop() throws {
            attempts += 1
            if attempts == 1 { throw Failure.injected }
        }
    }

    let stopper = FailOnceStopper()
    let boundary = CaptureStreamShutdownCoordinator {
        try await stopper.stop()
    }
    var machine = CaptureLifecycleMachine()
    let token = CaptureAttemptToken()

    #expect(machine.begin(token))
    #expect(machine.sourcesStarted(for: token))
    #expect(machine.requestTerminal(.save, for: token))

    #expect(!(await boundary.attemptStop()))
    #expect(await boundary.state == .retryableFailure)
    #expect(machine.stopFailed(for: token))
    #expect(machine.state == .incompleteActive)
    #expect(machine.state.requiresVisibleHUD)
    #expect(machine.state.blocksNormalTermination)
    #expect(!(await boundary.canReleaseResources))
    #expect(!(await boundary.claimResourceRelease()))
    #expect(machine.owns(token))
    #expect(!machine.begin(CaptureAttemptToken()))
    #expect(!machine.settle(.complete, for: token))

    #expect(machine.retryStop(for: token))
    #expect(await boundary.attemptStop())
    #expect(await boundary.state == .stopped)
    #expect(await boundary.canReleaseResources)
    #expect(await boundary.claimResourceRelease())
    #expect(!(await boundary.claimResourceRelease()))
    #expect(machine.settle(.complete, for: token))
    #expect(machine.state == .idle)
    #expect(await stopper.attempts == 2)
}

@Test("a confirmed already-stopped error releases once and preserves settlement intent")
func alreadyStoppedErrorSettlesWithoutRetry() async {
    enum AlreadyStopped: Error { case injected }

    actor AlreadyStoppedStopper {
        var attempts = 0

        func stop() throws {
            attempts += 1
            throw AlreadyStopped.injected
        }
    }

    let stopper = AlreadyStoppedStopper()
    let boundary = CaptureStreamShutdownCoordinator(
        stopOperation: {
            try await stopper.stop()
        },
        classifyError: { error in
            error is AlreadyStopped ? .confirmedStopped : .retryableFailure
        }
    )
    var machine = CaptureLifecycleMachine()
    let token = CaptureAttemptToken()

    #expect(machine.begin(token))
    #expect(machine.sourcesStarted(for: token))
    #expect(machine.requestTerminal(.save, for: token))
    #expect(await boundary.attemptStop())
    #expect(await boundary.state == .stopped)
    #expect(await stopper.attempts == 1)
    #expect(machine.terminalIntent == .save)
    #expect(await boundary.claimResourceRelease())
    #expect(!(await boundary.claimResourceRelease()))
    #expect(machine.settle(.complete, for: token))
    #expect(machine.state == .idle)
}

@Test("delegate stopped knowledge wins an in-flight stop-error race")
func delegateStoppedKnowledgeWinsStopErrorRace() async {
    actor SuspendedFailingStopper {
        enum Failure: Error { case injected }
        var continuation: CheckedContinuation<Void, Never>?

        func stop() async throws {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
            throw Failure.injected
        }

        func waitUntilStarted() async {
            while continuation == nil {
                await Task.yield()
            }
        }

        func finishWithFailure() {
            let continuation = continuation
            self.continuation = nil
            continuation?.resume()
        }
    }

    let stopper = SuspendedFailingStopper()
    let boundary = CaptureStreamShutdownCoordinator {
        try await stopper.stop()
    }
    let inFlightStop = Task {
        await boundary.attemptStop()
    }

    await stopper.waitUntilStarted()
    await boundary.confirmStopped()
    await stopper.finishWithFailure()

    #expect(await inFlightStop.value)
    #expect(await boundary.state == .stopped)
    #expect(await boundary.failureDescription == nil)
    #expect(await boundary.claimResourceRelease())
}
