from pathlib import Path
import shutil
import subprocess
import tempfile

import pytest


ROOT = Path(__file__).resolve().parents[1]
LIFECYCLE_SOURCE = (
    ROOT
    / "Sources"
    / "ZenithCaptureLifecycle"
    / "CaptureDeletionLifecycleMachine.swift"
)

HARNESS = r"""
import Foundation

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

let firstGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
let retryGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
let staleGeneration = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

var lifecycle = CaptureDeletionLifecycleMachine<String>()
require(!lifecycle.state.blocksCaptureStart, "idle permits capture")
require(!lifecycle.state.blocksNormalTermination, "idle permits termination")

let first = lifecycle.begin(identifier: "capture-a", generation: firstGeneration)!
require(lifecycle.state.isRunning, "begin enters running")
require(lifecycle.state.blocksCaptureStart, "running deletion blocks capture")
require(lifecycle.state.blocksNormalTermination, "running deletion blocks quit")
require(lifecycle.begin(identifier: "capture-a") == nil, "second deletion is rejected")
require(lifecycle.begin(identifier: "capture-b") == nil, "different deletion is rejected")

let stale = CaptureDeletionAttempt(generation: staleGeneration, identifier: "capture-a")
require(!lifecycle.settleComplete(stale), "stale success cannot settle owner")
require(!lifecycle.settleFailure(.retryable, for: stale), "stale failure cannot replace owner")
require(lifecycle.state.isRunning, "stale completion leaves owner running")

require(lifecycle.settleFailure(.notIndexed, for: first), "owner may enter recovery")
require(lifecycle.state.requiresRecovery, "not-indexed is recovery blocked")
require(lifecycle.state.blocksCaptureStart, "recovery blocks replacement capture")
require(lifecycle.state.blocksNormalTermination, "recovery blocks normal quit")
require(!lifecycle.canBegin(identifier: "capture-b"), "recovery preserves original authority")
require(lifecycle.canBegin(identifier: "capture-a"), "same capture may retry")

let retry = lifecycle.begin(identifier: "capture-a", generation: retryGeneration)!
require(retry != first, "retry receives a new generation")
require(!lifecycle.settleComplete(first), "old generation cannot settle retry")
require(lifecycle.owns(retry), "retry retains ownership")
require(lifecycle.settleComplete(retry), "confirmed retry settles")
require(lifecycle.state == .idle, "only confirmed completion returns idle")
require(!lifecycle.state.blocksCaptureStart, "completion permits capture")
require(!lifecycle.state.blocksNormalTermination, "completion permits quit")

print("capture deletion lifecycle harness passed")
"""


def test_capture_deletion_lifecycle_executes_in_swift():
    swiftc = shutil.which("swiftc")
    if swiftc is None:
        pytest.skip("swiftc is required for the deletion lifecycle harness")

    with tempfile.TemporaryDirectory(prefix="zenith-capture-deletion-") as temp:
        temp_path = Path(temp)
        main = temp_path / "main.swift"
        executable = temp_path / "capture-deletion-lifecycle-tests"
        main.write_text(HARNESS)

        compile_result = subprocess.run(
            [swiftc, str(LIFECYCLE_SOURCE), str(main), "-o", str(executable)],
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
        assert run_result.stdout.strip() == "capture deletion lifecycle harness passed"
