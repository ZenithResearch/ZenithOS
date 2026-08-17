import Foundation
import Testing
@testable import ZenithCaptureLifecycle

@Test("deletion attempts are exclusive and generation bound")
func deletionAttemptsAreExclusiveAndGenerationBound() {
    var machine = CaptureDeletionLifecycleMachine<String>()
    let firstGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let staleGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    #expect(!machine.state.blocksCaptureStart)
    #expect(!machine.state.blocksNormalTermination)
    let attempt = machine.begin(identifier: "capture-a", generation: firstGeneration)
    #expect(attempt != nil)
    #expect(machine.state.isRunning)
    #expect(machine.state.blocksCaptureStart)
    #expect(machine.state.blocksNormalTermination)
    #expect(machine.begin(identifier: "capture-a") == nil)
    #expect(machine.begin(identifier: "capture-b") == nil)

    let stale = CaptureDeletionAttempt(
        generation: staleGeneration,
        identifier: "capture-a"
    )
    #expect(!machine.settleComplete(stale))
    #expect(!machine.settleFailure(.retryable, for: stale))
    #expect(machine.state.isRunning)
}

@Test("failure retains authority for same-capture retry until complete")
func deletionFailureRequiresSameCaptureRetry() {
    var machine = CaptureDeletionLifecycleMachine<String>()
    let first = machine.begin(
        identifier: "capture-a",
        generation: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    )!

    #expect(machine.settleFailure(.notIndexed, for: first))
    #expect(machine.state.requiresRecovery)
    #expect(machine.state.blocksCaptureStart)
    #expect(machine.state.blocksNormalTermination)
    #expect(!machine.canBegin(identifier: "capture-b"))
    #expect(machine.canBegin(identifier: "capture-a"))

    let retry = machine.begin(
        identifier: "capture-a",
        generation: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    )!
    #expect(retry != first)
    #expect(!machine.settleComplete(first))
    #expect(machine.owns(retry))
    #expect(machine.settleComplete(retry))
    #expect(machine.state == .idle)
    #expect(!machine.state.blocksCaptureStart)
    #expect(!machine.state.blocksNormalTermination)
}
