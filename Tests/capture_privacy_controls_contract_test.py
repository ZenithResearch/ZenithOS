from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CAPTURE_DIR = ROOT / "Sources" / "ZenithOS" / "Features" / "FaceTimeCapture"
MANAGER = (CAPTURE_DIR / "FaceTimeCaptureManager.swift").read_text()
SC_ERROR_CLASSIFIER = (CAPTURE_DIR / "CaptureSCStreamStopErrorClassifier.swift").read_text()
FEATURE = (CAPTURE_DIR / "FaceTimeCaptureFeature.swift").read_text()
HUD = (CAPTURE_DIR / "HUDWindow.swift").read_text()
APP_DELEGATE = (ROOT / "Sources" / "ZenithOS" / "AppDelegate.swift").read_text()
LIFECYCLE = (
    ROOT / "Sources" / "ZenithCaptureLifecycle" / "CaptureLifecycleMachine.swift"
).read_text()
SHUTDOWN = (
    ROOT / "Sources" / "ZenithCaptureLifecycle" / "CaptureStreamShutdownCoordinator.swift"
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
    assert "attempt.pendingAudioURLs.append(url)" in recorder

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
    assert "for url in attempt.pendingAudioURLs" in discard
    assert "fileManager.removeItem(at: url)" in discard
    assert "TranscriptWriter.write" not in discard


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
    assert "TranscriptWriter.write" in persistence
    assert "markIncomplete(" in persistence
    assert "return .incomplete" in persistence
    assert "VaultConfig.dbPath" in MANAGER
    assert "Reveal Incomplete Capture" in FEATURE


def test_real_swift_lifecycle_tests_cover_interleaving_invariants_and_run_in_ci():
    assert 'name: "ZenithCaptureLifecycle"' in PACKAGE
    assert 'name: "ZenithCaptureLifecycleTests"' in PACKAGE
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


def test_privacy_documentation_matches_the_implemented_control_boundaries():
    assert "Cancel is the default action" in PRIVACY_DOC
    assert "reports **Recording** only after" in PRIVACY_DOC
    assert "forced visible and cannot be hidden" in PRIVACY_DOC
    assert "does not replace the\noperator's legal or organizational duties" in PRIVACY_DOC
    assert "Coordinated\nin-app deletion is still planned" in PRIVACY_DOC
