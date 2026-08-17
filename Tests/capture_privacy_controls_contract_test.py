from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CAPTURE_DIR = ROOT / "Sources" / "ZenithOS" / "Features" / "FaceTimeCapture"
MANAGER = (CAPTURE_DIR / "FaceTimeCaptureManager.swift").read_text()
SC_ERROR_CLASSIFIER = (CAPTURE_DIR / "CaptureSCStreamStopErrorClassifier.swift").read_text()
DELETION_RUNNER = (CAPTURE_DIR / "CaptureDeletionRunner.swift").read_text()
FEATURE = (CAPTURE_DIR / "FaceTimeCaptureFeature.swift").read_text()
HUD = (CAPTURE_DIR / "HUDWindow.swift").read_text()
APP_DELEGATE = (ROOT / "Sources" / "ZenithOS" / "AppDelegate.swift").read_text()
LIFECYCLE = (
    ROOT / "Sources" / "ZenithCaptureLifecycle" / "CaptureLifecycleMachine.swift"
).read_text()
SHUTDOWN = (
    ROOT / "Sources" / "ZenithCaptureLifecycle" / "CaptureStreamShutdownCoordinator.swift"
).read_text()
DELETION_LIFECYCLE = (
    ROOT
    / "Sources"
    / "ZenithCaptureLifecycle"
    / "CaptureDeletionLifecycleMachine.swift"
).read_text()
LIFECYCLE_TESTS = (
    ROOT
    / "Tests"
    / "ZenithCaptureLifecycleTests"
    / "CaptureLifecycleMachineTests.swift"
).read_text()
PRIVACY_DOC = (ROOT / "docs" / "capture-privacy.md").read_text()
PACKAGE = (ROOT / "Package.swift").read_text()
CI = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
CAPTURE_MODELS = (
    ROOT / "Sources" / "ZenithCaptureCore" / "CaptureModels.swift"
).read_text()
CAPTURE_PERSISTENCE = (
    ROOT / "Sources" / "ZenithCaptureCore" / "CapturePersistence.swift"
).read_text()
ASSET_STORE = (
    ROOT / "Sources" / "ZenithCaptureCore" / "AssetStore.swift"
).read_text()
CAPTURE_DELETION = (
    ROOT / "Sources" / "ZenithCaptureCore" / "CaptureDeletion.swift"
).read_text()


def _body(source: str, start: str, end: str) -> str:
    return source.split(start, 1)[1].split(end, 1)[0]


def test_menu_and_hud_share_one_safe_default_consent_gate():
    assert "case .idle:      self.requestCaptureStart()" in FEATURE
    assert "@objc private func start()     { requestCaptureStart() }" in FEATURE

    consent = _body(
        FEATURE,
        "private func requestCaptureStart()",
        "// MARK: - State sync",
    )
    cancel = 'alert.addButton(withTitle: "Cancel")'
    start = 'alert.addButton(withTitle: "Start Recording")'
    assert consent.index(cancel) < consent.index(start)
    assert "alert.runModal() == .alertSecondButtonReturn" in consent
    assert "microphone and system output from the full display" in consent
    assert "participant has consented to this recording" in consent


def test_one_attempt_bound_task_owns_the_complete_session_lifecycle():
    assert "private var lifecycleTask: Task<Void, Never>?" in MANAGER
    assert "private var currentAttempt: CaptureAttempt?" in MANAGER
    assert "let token: CaptureAttemptToken" in MANAGER
    assert "await self?.runCaptureSession(attempt)" in MANAGER

    run = _body(MANAGER, "private func runCaptureSession", "@discardableResult")
    assert "beginCapture(attempt)" in run
    assert "await attempt.nextTerminalIntent()" in run
    assert "completeTerminalOperation(" in run
    assert "lifecycle.settle(settlement, for: attempt.token)" in run
    assert run.index("lifecycle.settle") < run.index("lifecycleTask = nil")


def test_callback_bridges_reject_stale_streams_and_attempts():
    assert "let attemptToken: CaptureAttemptToken" in MANAGER
    assert "streamIdentity == identity" in MANAGER
    assert "streamIdentity == identity ? self.recorder : nil" in MANAGER
    assert "attempt.token == token" in MANAGER
    assert "ObjectIdentifier(ownedStream) == stream" in MANAGER
    assert "lifecycle.owns(token)" in MANAGER


def test_cleanup_owns_only_current_attempt_files_and_writes_no_transcript():
    recorder = _body(MANAGER, "private func makeOwnedRecorder", "private func ensureCurrent")
    assert "try ensureStarting(attempt)" in recorder
    assert "guard !fileManager.fileExists(atPath: url.path)" in recorder
    assert "attempt.rememberPendingAudioURL(url)" in recorder
    assert "capturePersistence.captureAudioOwnership(" in recorder
    assert "attempt.rememberAudioOwnership(ownership)" in recorder
    assert recorder.index("let recorder = try AudioRecorder") < recorder.index(
        "attempt.rememberPendingAudioURL(url)"
    ) < recorder.index("capturePersistence.captureAudioOwnership(")
    catch_body = recorder[recorder.index("} catch {") :]
    assert "attempt.rememberPendingAudioURL(url)" in catch_body

    terminal = _body(
        MANAGER,
        "private func completeTerminalOperation",
        "private func attemptSystemStop",
    )
    assert "let micResult = stopMic(attempt)" in terminal
    assert "var stopped = await attemptSystemStop(attempt)" in terminal
    assert "lifecycle.stopFailed(for: attempt.token)" in terminal
    assert "await attempt.nextStopRetry()" in terminal
    assert terminal.index("if stopped") < terminal.index("finalizeStoppedSystem(attempt)")

    discard = _body(MANAGER, "private func discardFinalized", "private func markIncomplete")
    assert "capturePersistence.discardCapturedAudio(" in discard
    assert "ownerships: Array(attempt.audioOwnershipByURL.values)" in discard
    assert "unownedURLs: attempt.unownedAudioURLs" in discard
    assert "storageAuthorization: attempt.storageAuthorization" in discard
    assert "fileManager.removeItem" not in discard
    assert "TranscriptWriter.write" not in discard

    session = _body(MANAGER, "private func runCaptureSession", "@discardableResult")
    assert 'requestTerminal(\n                        .discard' in session
    assert "completeTerminalOperation(" in session
    assert "case .discard:\n                    return discardFinalized(attempt)" in MANAGER
    termination = _body(MANAGER, "func prepareForTermination", "// MARK: - One-task lifecycle")
    assert ".discard," in termination
    assert "await task.value" in termination
    assert '"Recovery paths:' in MANAGER


def test_hud_cannot_hide_while_capture_is_active():
    assert "public var requiresVisibleHUD" in LIFECYCLE
    assert "case .starting, .recording, .stopping, .incompleteActive:" in LIFECYCLE
    assert "guard force || allowsHiding" in HUD
    assert "allowsHiding = !state.requiresVisibleHUD" in HUD
    assert "if state.requiresVisibleHUD" in FEATURE
    assert 'hudItem.title       = "HUD Visible While Capturing"' in FEATURE


def test_termination_awaits_the_owner_task_and_blocks_incomplete_persistence():
    assert "func applicationShouldTerminate" in APP_DELEGATE
    assert "return .terminateLater" in APP_DELEGATE
    assert "await feature.prepareForTermination()" in APP_DELEGATE
    assert "reply(toApplicationShouldTerminate: canTerminate)" in APP_DELEGATE

    termination = _body(
        MANAGER,
        "func prepareForTermination() async -> Bool",
        "// MARK: - One-task lifecycle",
    )
    assert "let task = lifecycleTask" in termination
    assert "requestTerminal(" in termination
    assert "case .stopping:" in termination
    assert "await task.value" in termination
    assert "if state == .incomplete" in termination
    assert "return false" in termination
    assert "case .incompleteActive:" in termination
    assert "guard await attempt.stopOutcome" in termination

    persistence = _body(
        MANAGER,
        "private func finishAndPersist",
        "private func discardFinalized",
    )
    assert "capturePersistence.persist" in persistence
    assert "captureID: attempt.captureID" in persistence
    assert "lastCaptureBundle = bundle" in persistence
    assert "markIncomplete(" in persistence
    assert "return .incomplete" in persistence
    assert "persistenceResidualURLs: residualURLs" in persistence
    assert "Reveal Incomplete Capture" in FEATURE


def test_attempt_uuid_is_the_persistent_filename_and_database_identity():
    startup = _body(MANAGER, "func startCapture()", "func stopCapture()")
    assert "let captureID = CaptureID(rawValue: token.rawValue)" in startup
    assert "storageLayout.audioDestination(" in startup
    assert "role: .you" in startup
    assert "role: .remote" in startup
    assert "public let captureID: CaptureID" in CAPTURE_MODELS
    assert "<capture-uuid>" in PRIVACY_DOC

    assert "capture_id        TEXT" in ASSET_STORE
    assert "ALTER TABLE assets ADD COLUMN capture_id TEXT" in ASSET_STORE
    assert "PRAGMA user_version" in ASSET_STORE
    assert "supportedSchemaVersion" in ASSET_STORE
    assert "newer than supported" in ASSET_STORE
    assert "BEGIN IMMEDIATE" in ASSET_STORE
    assert "INSERT OR IGNORE" not in ASSET_STORE
    assert "sqlite3_step(statement)" in ASSET_STORE
    assert "guard result == SQLITE_DONE" in ASSET_STORE


def test_persistence_contract_stages_quotes_and_reports_owned_residuals():
    assert 'appendingPathComponent(".\\(filename).staging")' in CAPTURE_MODELS
    assert "try store.registerCapture(draft)" in CAPTURE_PERSISTENCE
    assert "publishedMoves.reversed()" in CAPTURE_PERSISTENCE
    assert "CapturePersistenceError" in CAPTURE_PERSISTENCE
    assert "residualURLs" in CAPTURE_PERSISTENCE
    assert 'case 0x0A: encoded += "\\\\n"' in CAPTURE_PERSISTENCE
    assert "cannot form one cross-resource atomic" in PRIVACY_DOC
    assert "sqlite3_get_autocommit" in ASSET_STORE
    assert "committedAfterReportedError" in ASSET_STORE
    assert "case let .indeterminate" in CAPTURE_PERSISTENCE
    assert "fileIdentity(at:" in CAPTURE_PERSISTENCE
    assert "exactly one you and one remote" in CAPTURE_PERSISTENCE
    assert "maximumCaptureSeconds" in CAPTURE_PERSISTENCE


def test_real_swift_lifecycle_tests_cover_interleaving_invariants_and_run_in_ci():
    assert 'name: "ZenithCaptureLifecycle"' in PACKAGE
    assert 'name: "ZenithCaptureLifecycleTests"' in PACKAGE
    assert 'name: "ZenithCaptureCore"' in PACKAGE
    assert 'name: "ZenithCaptureCoreTests"' in PACKAGE
    assert "staleAttemptCannotMutateNewAttempt" in LIFECYCLE_TESTS
    assert "firstTerminalIntentWins" in LIFECYCLE_TESTS
    assert "startupDiscardRequiresSettlement" in LIFECYCLE_TESTS
    assert "incompleteSettlementBlocksNewAttempt" in LIFECYCLE_TESTS
    assert "streamStopFailureIsRetryableAndVisible" in LIFECYCLE_TESTS
    assert "alreadyStoppedErrorSettlesWithoutRetry" in LIFECYCLE_TESTS
    assert "delegateStoppedKnowledgeWinsStopErrorRace" in LIFECYCLE_TESTS
    assert "try await stopOperation()" in SHUTDOWN
    assert "state = .retryableFailure" in SHUTDOWN
    assert "state = .stopped" in SHUTDOWN
    assert "case confirmedStopped" in SHUTDOWN
    assert "if classifyError(error) == .confirmedStopped" in SHUTDOWN
    assert "public func confirmStopped" in SHUTDOWN
    assert "public var canReleaseResources" in SHUTDOWN
    assert "public func claimResourceRelease" in SHUTDOWN
    assert "await streamShutdown.claimResourceRelease()" in MANAGER
    assert "public var blocksNormalTermination" in LIFECYCLE
    assert "run: swift test" in CI


def test_screen_capture_adapter_only_releases_for_positive_stopped_knowledge():
    classifier = _body(
        SC_ERROR_CLASSIFIER,
        "static func classify",
        "\n    }\n}",
    )
    assert "frameworkError.domain == SCStreamErrorDomain" in classifier
    assert "SCStreamError.Code.attemptToStopStreamState.rawValue" in classifier
    assert "else { return .retryableFailure }" in classifier
    assert "return .confirmedStopped" in classifier

    callback = _body(MANAGER, "private func systemSourceStopped", "// MARK: - Terminal operations")
    assert "attempt.systemStreamKnownStopped = true" in callback
    assert "await attempt.streamShutdown?.confirmStopped()" in callback
    assert "case .incompleteActive:" in callback
    assert "requestStopRetry(for: attempt)" in callback

    startup = _body(MANAGER, "private func startSystemCapture", "private func systemSourceStopped")
    assert "try await stream.startCapture()" in startup
    assert "attempt.systemStreamKnownStopped = true" in startup
    assert "await attempt.streamShutdown?.confirmStopped()" in startup


def test_deletion_ui_is_confirmed_uuid_only_and_fail_closed():
    assert 'title: "Move Last Capture to Trash…"' in FEATURE
    assert "@objc private func deleteLast() { requestLastCaptureDeletion() }" in FEATURE

    confirmation = _body(
        FEATURE,
        "private func requestLastCaptureDeletion()",
        "// MARK: - State sync",
    )
    cancel = 'alert.addButton(withTitle: "Cancel")'
    delete = 'alert.addButton(withTitle: "Move to Trash")'
    assert confirmation.index(cancel) < confirmation.index(delete)
    assert "alert.runModal() == .alertSecondButtonReturn" in confirmation
    assert confirmation.count("manager.canDeleteLastCapture") >= 2
    assert "manager.deleteLastCapture()" in confirmation

    deletion = _body(
        MANAGER,
        "func deleteLastCapture()",
        "/// Await the one lifecycle task",
    )
    assert "let captureID = lastCaptureBundle?.captureID" in deletion
    assert "runner.delete(captureID: attempt.identifier)" in deletion
    assert "artifactURLs" not in deletion
    assert "transcriptURL" not in deletion
    assert "databaseURL" not in deletion
    assert "func deleteLastCapture()" in MANAGER

    assert "protocol CaptureDeletionRunning: Sendable" in DELETION_RUNNER
    assert "func delete(captureID: CaptureID)" in DELETION_RUNNER
    assert "actor SystemCaptureDeletionRunner" in DELETION_RUNNER
    assert "CaptureDeletion(layout: layout)" in DELETION_RUNNER
    assert "result.captureID == captureID" in DELETION_RUNNER
    assert "result.removedRowCount == 3" in DELETION_RUNNER
    assert "result.movedItems.count + result.alreadyMissingURLs.count == 3" in DELETION_RUNNER
    assert "error.kind" in DELETION_RUNNER
    assert "error.message" not in DELETION_RUNNER
    assert "error.failedPaths" not in DELETION_RUNNER
    assert "error.recoveryPaths" not in DELETION_RUNNER
    assert "CaptureArtifactBundle" not in DELETION_RUNNER

    finish = _body(MANAGER, "private func finishDeletion", "// MARK: - One-task lifecycle")
    assert finish.index("deletionLifecycle.owns(attempt)") < finish.index("deletionTask = nil")
    assert "lastCaptureBundle?.captureID == attempt.identifier" in finish
    assert "lastCaptureBundle = nil" in finish
    assert "lastTranscriptURL = nil" in finish
    failure = finish.split("case let .failure(kind):", 1)[1]
    assert "lastCaptureBundle = nil" not in failure
    assert "lastTranscriptURL = nil" not in failure
    assert "settleFailure(kind, for: attempt)" in failure

    assert "case recoveryBlocked" in DELETION_LIFECYCLE
    assert "blocksCaptureStart" in DELETION_LIFECYCLE
    assert "blocksNormalTermination" in DELETION_LIFECYCLE
    assert "deletionTask == nil" in MANAGER
    assert "await task.value" in _body(
        MANAGER,
        "func prepareForTermination() async -> Bool",
        "// MARK: - Deletion lifecycle",
    )
    assert "let captureNeedsHUD = manager.state != .idle" in FEATURE
    assert "if captureNeedsHUD { hud.show() }" in FEATURE


def test_deletion_failure_status_cannot_expose_core_paths_or_messages():
    status = _body(MANAGER, "private func deletionRecoveryStatus", "private func incompleteStatus")
    assert "localizedDescription" not in status
    assert "failedPaths" not in status
    assert "recoveryPaths" not in status
    assert "some files may already be in Trash" in status
    assert "no deletion was confirmed" in status


def test_privacy_documentation_matches_the_implemented_control_boundaries():
    assert "Cancel is the default action" in PRIVACY_DOC
    assert "reports **Recording** only after" in PRIVACY_DOC
    assert "forced visible and cannot be hidden" in PRIVACY_DOC
    assert "does not replace the\noperator's legal or organizational duties" in PRIVACY_DOC
    assert "coordinated deletion API" in PRIVACY_DOC
    assert "exposes **Move Last Capture to Trash…**" in PRIVACY_DOC
    assert "last completed capture\nknown to the current daemon process" in PRIVACY_DOC
    assert "supplies only that bundle's\nnon-NULL capture UUID" in PRIVACY_DOC
    assert "Trash and SQLite do not form one atomic transaction" in PRIVACY_DOC
    assert "public func delete(captureID: CaptureID)" in CAPTURE_DELETION
    assert "CaptureArtifactBundle" not in _body(
        CAPTURE_DELETION,
        "public final class CaptureDeletion",
        "private func result",
    )
    assert "SystemTrashRecycler" in CAPTURE_DELETION
    assert "public protocol CaptureItemRecycling" not in CAPTURE_DELETION
    assert "public struct SystemTrashRecycler" not in CAPTURE_DELETION
    assert "case notIndexed" in CAPTURE_DELETION
    assert "completedStoredPaths" in ASSET_STORE
    assert "migrateIfNeeded: false" in ASSET_STORE
    assert "capture rows remain after checked deletion" in ASSET_STORE
    assert "sqlite3_get_autocommit" in ASSET_STORE
