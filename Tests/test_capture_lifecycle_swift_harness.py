from pathlib import Path
import shutil
import subprocess
import tempfile

import pytest


ROOT = Path(__file__).resolve().parents[1]
LIFECYCLE_SOURCE = (
    ROOT / "Sources" / "ZenithCaptureLifecycle" / "CaptureLifecycleMachine.swift"
)
SHUTDOWN_SOURCE = (
    ROOT
    / "Sources"
    / "ZenithCaptureLifecycle"
    / "CaptureStreamShutdownCoordinator.swift"
)
SC_ERROR_CLASSIFIER_SOURCE = (
    ROOT
    / "Sources"
    / "ZenithOS"
    / "Features"
    / "FaceTimeCapture"
    / "CaptureSCStreamStopErrorClassifier.swift"
)

HARNESS = r"""
import Foundation
import ScreenCaptureKit
import ZenithCaptureLifecycle

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

let old = CaptureAttemptToken(
    rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
)
let current = CaptureAttemptToken(
    rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
)

var stale = CaptureLifecycleMachine()
require(stale.begin(old), "old attempt begins")
require(stale.requestTerminal(.discard, for: old), "old discard is accepted")
require(stale.state == .stopping, "discard remains stopping before settlement")
require(stale.settle(.complete, for: old), "old cleanup settles")
require(stale.begin(current), "new attempt begins after settlement")
require(!stale.sourcesStarted(for: old), "old readiness is rejected")
require(!stale.requestTerminal(.discard, for: old), "old failure is rejected")
require(!stale.settle(.complete, for: old), "old cleanup cannot settle current")
require(stale.owns(current), "new attempt remains owned")
require(stale.state == .starting, "stale events do not change new state")

var firstIntent = CaptureLifecycleMachine()
let saving = CaptureAttemptToken()
require(firstIntent.begin(saving), "save attempt begins")
require(firstIntent.sourcesStarted(for: saving), "both sources become live")
require(firstIntent.requestTerminal(.save, for: saving), "user stop selects save")
require(!firstIntent.requestTerminal(.discard, for: saving), "late failure cannot replace save")
require(firstIntent.terminalIntent == .save, "save remains terminal intent")

var termination = CaptureLifecycleMachine()
let starting = CaptureAttemptToken()
require(termination.begin(starting), "termination attempt begins")
require(termination.requestTerminal(.discard, for: starting), "quit selects discard")
require(termination.state == .stopping, "quit does not return idle before cleanup")
require(!termination.sourcesStarted(for: starting), "cancelled startup cannot become recording")
require(termination.settle(.complete, for: starting), "termination cleanup settles")
require(termination.state == .idle, "idle is reached only after settlement")

var incomplete = CaptureLifecycleMachine()
let broken = CaptureAttemptToken()
require(incomplete.begin(broken), "incomplete attempt begins")
require(incomplete.sourcesStarted(for: broken), "incomplete attempt records")
require(incomplete.requestTerminal(.save, for: broken), "incomplete attempt stops")
require(incomplete.settle(.incomplete, for: broken), "persistence marks incomplete")
require(incomplete.state == .incomplete, "incomplete state is retained")
require(incomplete.owns(broken), "incomplete bundle remains attempt-bound")
require(!incomplete.begin(CaptureAttemptToken()), "incomplete bundle blocks reuse")

actor FailOnceStopper {
    var attempts = 0

    func stop() throws {
        attempts += 1
        if attempts == 1 {
            throw NSError(
                domain: SCStreamErrorDomain,
                code: SCStreamError.Code.failedToStopAudioCapture.rawValue
            )
        }
    }
}

let stopper = FailOnceStopper()
let boundary = CaptureStreamShutdownCoordinator(
    stopOperation: {
        try await stopper.stop()
    },
    classifyError: { error in
        CaptureSCStreamStopErrorClassifier.classify(error)
    }
)
var activeFailure = CaptureLifecycleMachine()
let active = CaptureAttemptToken()
require(activeFailure.begin(active), "active stop attempt begins")
require(activeFailure.sourcesStarted(for: active), "active stop sources start")
require(activeFailure.requestTerminal(.save, for: active), "active stop selects save")

let firstStop = await boundary.attemptStop()
let firstBoundaryState = await boundary.state
require(!firstStop, "injected framework stop error is not swallowed")
require(firstBoundaryState == .retryableFailure, "framework failure remains retryable")
require(activeFailure.stopFailed(for: active), "lifecycle records active stop failure")
require(activeFailure.state == .incompleteActive, "stop failure never returns idle")
require(activeFailure.state.requiresVisibleHUD, "active stop failure requires visible HUD")
require(activeFailure.state.blocksNormalTermination, "active stop failure blocks quit")
let firstCanRelease = await boundary.canReleaseResources
require(!firstCanRelease, "failed stop retains framework-owned resources")
let firstReleaseClaim = await boundary.claimResourceRelease()
require(!firstReleaseClaim, "failed stop cannot authorize recorder release")
require(activeFailure.owns(active), "failed stream stays attempt-owned")
require(!activeFailure.settle(.complete, for: active), "failed stop cannot settle complete")

require(activeFailure.retryStop(for: active), "stop failure accepts retry")
let secondStop = await boundary.attemptStop()
let secondBoundaryState = await boundary.state
require(secondStop, "retry reaches the injected boundary")
require(secondBoundaryState == .stopped, "successful retry is stopped")
let secondCanRelease = await boundary.canReleaseResources
require(secondCanRelease, "successful stop permits recorder release")
let secondReleaseClaim = await boundary.claimResourceRelease()
require(secondReleaseClaim, "successful stop authorizes recorder release")
let duplicateReleaseClaim = await boundary.claimResourceRelease()
require(!duplicateReleaseClaim, "recorder release authorization is one-shot")
require(activeFailure.settle(.complete, for: active), "successful retry may settle")
require(activeFailure.state == .idle, "idle follows successful retry settlement")
let stopAttempts = await stopper.attempts
require(stopAttempts == 2, "framework boundary was retried exactly once")

actor AlreadyStoppedStopper {
    var attempts = 0

    func stop() throws {
        attempts += 1
        throw NSError(
            domain: SCStreamErrorDomain,
            code: SCStreamError.Code.attemptToStopStreamState.rawValue
        )
    }
}

let alreadyStoppedStopper = AlreadyStoppedStopper()
let alreadyStoppedBoundary = CaptureStreamShutdownCoordinator(
    stopOperation: {
        try await alreadyStoppedStopper.stop()
    },
    classifyError: { error in
        CaptureSCStreamStopErrorClassifier.classify(error)
    }
)
var alreadyStopped = CaptureLifecycleMachine()
let alreadyStoppedToken = CaptureAttemptToken()
require(alreadyStopped.begin(alreadyStoppedToken), "already-stopped attempt begins")
require(alreadyStopped.sourcesStarted(for: alreadyStoppedToken), "already-stopped sources start")
require(alreadyStopped.requestTerminal(.save, for: alreadyStoppedToken), "original save intent is selected")
let classifiedStop = await alreadyStoppedBoundary.attemptStop()
require(classifiedStop, "confirmed already-stopped error authorizes settlement")
let classifiedState = await alreadyStoppedBoundary.state
require(classifiedState == .stopped, "confirmed already-stopped error reaches stopped")
let classifiedAttempts = await alreadyStoppedStopper.attempts
require(classifiedAttempts == 1, "already-stopped classification does not retry the framework")
require(alreadyStopped.terminalIntent == .save, "already-stopped classification preserves save intent")
let classifiedRelease = await alreadyStoppedBoundary.claimResourceRelease()
require(classifiedRelease, "confirmed stopped state authorizes recorder release")
let duplicateClassifiedRelease = await alreadyStoppedBoundary.claimResourceRelease()
require(!duplicateClassifiedRelease, "confirmed stopped release remains one-shot")
require(alreadyStopped.settle(.complete, for: alreadyStoppedToken), "confirmed stopped attempt settles")
require(alreadyStopped.state == .idle, "confirmed stopped settlement reaches idle")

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

let delegateStopper = SuspendedFailingStopper()
let delegateBoundary = CaptureStreamShutdownCoordinator {
    try await delegateStopper.stop()
}
let inFlightStop = Task {
    await delegateBoundary.attemptStop()
}
await delegateStopper.waitUntilStarted()
await delegateBoundary.confirmStopped()
await delegateStopper.finishWithFailure()
let delegateConfirmedStop = await inFlightStop.value
require(delegateConfirmedStop, "delegate confirmation wins an in-flight stop-error race")
let delegateConfirmedState = await delegateBoundary.state
require(delegateConfirmedState == .stopped, "late stop error cannot overwrite delegate stopped knowledge")
let delegateConfirmedFailure = await delegateBoundary.failureDescription
require(delegateConfirmedFailure == nil, "delegate-confirmed stop does not retain a failure")
let delegateRelease = await delegateBoundary.claimResourceRelease()
require(delegateRelease, "delegate-confirmed stop authorizes one release")

print("capture lifecycle harness passed")
"""


def test_capture_lifecycle_interleavings_execute_in_swift():
    swiftc = shutil.which("swiftc")
    if swiftc is None:
        pytest.skip("swiftc is required for the macOS capture lifecycle harness")

    with tempfile.TemporaryDirectory(prefix="zenith-capture-lifecycle-") as temp:
        temp_path = Path(temp)
        main = temp_path / "main.swift"
        executable = temp_path / "capture-lifecycle-tests"
        lifecycle_library = temp_path / "libZenithCaptureLifecycle.dylib"
        lifecycle_module = temp_path / "ZenithCaptureLifecycle.swiftmodule"
        main.write_text(HARNESS)

        module_result = subprocess.run(
            [
                swiftc,
                str(LIFECYCLE_SOURCE),
                str(SHUTDOWN_SOURCE),
                "-emit-library",
                "-emit-module",
                "-module-name",
                "ZenithCaptureLifecycle",
                "-emit-module-path",
                str(lifecycle_module),
                "-o",
                str(lifecycle_library),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert module_result.returncode == 0, module_result.stderr

        compile_result = subprocess.run(
            [
                swiftc,
                str(SC_ERROR_CLASSIFIER_SOURCE),
                str(main),
                "-I",
                str(temp_path),
                "-L",
                str(temp_path),
                "-lZenithCaptureLifecycle",
                "-framework",
                "ScreenCaptureKit",
                "-Xlinker",
                "-rpath",
                "-Xlinker",
                str(temp_path),
                "-o",
                str(executable),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert compile_result.returncode == 0, compile_result.stderr

        run_result = subprocess.run(
            [str(executable)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert run_result.returncode == 0, run_result.stderr
        assert run_result.stdout.strip() == "capture lifecycle harness passed"
