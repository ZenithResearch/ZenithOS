import AVFoundation
import ScreenCaptureKit
import ZenithCaptureCore
import ZenithCaptureLifecycle

// MARK: - Per-stream callback bridge

/// A bridge belongs to exactly one attempt and one SCStream. It rejects callbacks
/// from any other stream before they can reach that attempt's recorder or manager.
private final class CaptureSCBridge: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    typealias StopHandler = @Sendable (CaptureAttemptToken, ObjectIdentifier, Error) -> Void

    let attemptToken: CaptureAttemptToken
    private let stopHandler: StopHandler
    private let lock = NSLock()
    private var streamIdentity: ObjectIdentifier?
    private var recorder: AudioRecorder?

    init(attemptToken: CaptureAttemptToken, stopHandler: @escaping StopHandler) {
        self.attemptToken = attemptToken
        self.stopHandler = stopHandler
    }

    func bind(stream: SCStream, recorder: AudioRecorder) {
        lock.lock()
        streamIdentity = ObjectIdentifier(stream)
        self.recorder = recorder
        lock.unlock()
    }

    func detachRecorder(for stream: SCStream?) -> AudioRecorder? {
        lock.lock()
        defer { lock.unlock() }
        if let stream, streamIdentity != ObjectIdentifier(stream) { return nil }
        let detached = recorder
        recorder = nil
        streamIdentity = nil
        return detached
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let identity = ObjectIdentifier(stream)
        lock.lock()
        let isOwner = streamIdentity == identity
        lock.unlock()
        guard isOwner else { return }
        stopHandler(attemptToken, identity, error)
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .audio else { return }

        let identity = ObjectIdentifier(stream)
        lock.lock()
        let recorder = streamIdentity == identity ? self.recorder : nil
        lock.unlock()
        guard let recorder else { return }

        guard
            let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
            let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
            let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)?.pointee
        else { return }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: asbd.mSampleRate,
            channels: AVAudioChannelCount(asbd.mChannelsPerFrame),
            interleaved: false
        ) else { return }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return }
        pcm.frameLength = frameCount

        var pointer: UnsafeMutablePointer<Int8>?
        var length = 0
        CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &length,
            dataPointerOut: &pointer
        )
        guard let source = pointer else { return }

        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        for channel in 0 ..< Int(asbd.mChannelsPerFrame) {
            guard let destination = pcm.floatChannelData?[channel] else { continue }
            for frame in 0 ..< Int(frameCount) {
                let offset = frame * bytesPerFrame + channel * MemoryLayout<Float>.size
                var value: Float = 0
                withUnsafeMutableBytes(of: &value) {
                    $0.copyMemory(
                        from: UnsafeRawBufferPointer(
                            start: source.advanced(by: offset),
                            count: MemoryLayout<Float>.size
                        )
                    )
                }
                destination[frame] = value
            }
        }

        let mono: AVAudioPCMBuffer
        if pcm.format.channelCount == 1 {
            mono = pcm
        } else {
            let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: pcm.format.sampleRate,
                channels: 1,
                interleaved: false
            )!
            let mixed = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: pcm.frameLength)!
            mixed.frameLength = pcm.frameLength
            if let left = pcm.floatChannelData?[0],
               let right = pcm.floatChannelData?[1],
               let destination = mixed.floatChannelData?[0] {
                for frame in 0 ..< Int(pcm.frameLength) {
                    destination[frame] = (left[frame] + right[frame]) * 0.5
                }
            }
            mono = mixed
        }

        recorder.append(mono)
    }
}

private final class CaptureSCStreamStopper: @unchecked Sendable {
    private let stream: SCStream

    init(stream: SCStream) {
        self.stream = stream
    }

    func stop() async throws {
        try await stream.stopCapture()
    }
}

// MARK: - Capture manager

@MainActor
final class FaceTimeCaptureManager: NSObject, ObservableObject {
    typealias State = CaptureLifecycleState

    private enum CaptureStartError: LocalizedError {
        case staleAttempt
        case attemptStopping
        case noDisplay
        case micConverter
        case audioDestinationExists(String)
        case storageAuthorizationMissing

        var errorDescription: String? {
            switch self {
            case .staleAttempt:
                return "The capture attempt is no longer current"
            case .attemptStopping:
                return "The capture attempt is already stopping"
            case .noDisplay:
                return "No display is available for system-output capture"
            case .micConverter:
                return "The microphone audio converter could not be created"
            case let .audioDestinationExists(filename):
                return "The audio destination already exists: \(filename)"
            case .storageAuthorizationMissing:
                return "The capture storage authorization is missing"
            }
        }
    }

    private final class CaptureAttempt {
        let token: CaptureAttemptToken
        let captureID: CaptureID
        let callDate: Date
        let youDestination: CaptureAudioDestination
        let remoteDestination: CaptureAudioDestination
        let streamBridge: CaptureSCBridge

        var pendingAudioURLs: [URL] = []
        var audioOwnershipByURL: [URL: CaptureAudioOwnership] = [:]
        var storageAuthorization: CaptureStorageAuthorization?
        var audioEngine: AVAudioEngine?
        var audioEngineObserver: Any?
        var micTapInstalled = false
        var youRecorder: AudioRecorder?
        var stream: SCStream?
        var streamShutdown: CaptureStreamShutdownCoordinator?
        var systemStreamKnownStopped = false
        var terminalCompletionStatus: String?

        private var queuedIntent: CaptureTerminalIntent?
        private var terminalContinuation: CheckedContinuation<CaptureTerminalIntent, Never>?
        private var stopRetryQueued = false
        private var stopRetryContinuation: CheckedContinuation<Void, Never>?
        private(set) var stopGeneration = 0
        private var stopOutcomes: [Int: Bool] = [:]
        private var stopOutcomeWaiters: [Int: [CheckedContinuation<Bool, Never>]] = [:]

        func rememberPendingAudioURL(_ url: URL) {
            let normalized = url.standardizedFileURL
            if !pendingAudioURLs.contains(where: { $0.standardizedFileURL == normalized }) {
                pendingAudioURLs.append(url)
            }
        }

        func rememberAudioOwnership(_ ownership: CaptureAudioOwnership) {
            rememberPendingAudioURL(ownership.url)
            audioOwnershipByURL[ownership.url.standardizedFileURL] = ownership
        }

        func audioOwnership(for url: URL) -> CaptureAudioOwnership? {
            audioOwnershipByURL[url.standardizedFileURL]
        }

        var unownedAudioURLs: [URL] {
            pendingAudioURLs.filter { audioOwnership(for: $0) == nil }
        }

        init(
            token: CaptureAttemptToken,
            captureID: CaptureID,
            callDate: Date,
            youDestination: CaptureAudioDestination,
            remoteDestination: CaptureAudioDestination,
            streamBridge: CaptureSCBridge
        ) {
            self.token = token
            self.captureID = captureID
            self.callDate = callDate
            self.youDestination = youDestination
            self.remoteDestination = remoteDestination
            self.streamBridge = streamBridge
        }

        func deliver(_ intent: CaptureTerminalIntent) {
            if let terminalContinuation {
                self.terminalContinuation = nil
                terminalContinuation.resume(returning: intent)
            } else {
                queuedIntent = intent
            }
        }

        func nextTerminalIntent() async -> CaptureTerminalIntent {
            if let queuedIntent {
                self.queuedIntent = nil
                return queuedIntent
            }
            return await withCheckedContinuation { continuation in
                terminalContinuation = continuation
            }
        }

        @discardableResult
        func beginStopAttempt() -> Int {
            stopGeneration += 1
            return stopGeneration
        }

        func reportStopOutcome(_ succeeded: Bool, generation: Int) {
            if let waiters = stopOutcomeWaiters.removeValue(forKey: generation) {
                waiters.forEach { $0.resume(returning: succeeded) }
            } else {
                stopOutcomes[generation] = succeeded
            }
        }

        func stopOutcome(for generation: Int) async -> Bool {
            if let outcome = stopOutcomes.removeValue(forKey: generation) {
                return outcome
            }
            return await withCheckedContinuation { continuation in
                stopOutcomeWaiters[generation, default: []].append(continuation)
            }
        }

        func deliverStopRetry() {
            if let stopRetryContinuation {
                self.stopRetryContinuation = nil
                stopRetryContinuation.resume()
            } else {
                stopRetryQueued = true
            }
        }

        func nextStopRetry() async {
            if stopRetryQueued {
                stopRetryQueued = false
                return
            }
            await withCheckedContinuation { continuation in
                stopRetryContinuation = continuation
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var deletionState: CaptureDeletionLifecycleState<CaptureID> = .idle
    @Published private(set) var lastTranscriptURL: URL?
    @Published private(set) var lastCaptureBundle: CaptureArtifactBundle?
    @Published private(set) var incompleteCaptureURLs: [URL] = []
    @Published private(set) var statusMessage: String = "Idle"

    var remoteLabel: String = "Remote"

    private var lifecycle = CaptureLifecycleMachine()
    private var deletionLifecycle = CaptureDeletionLifecycleMachine<CaptureID>()
    private var currentAttempt: CaptureAttempt?
    private var lifecycleTask: Task<Void, Never>?
    private var deletionTask: Task<Bool, Never>?
    private let storageLayout: CaptureStorageLayout
    private let deletionRunner: any CaptureDeletionRunning
    private lazy var capturePersistence = CapturePersistence(layout: storageLayout)

    override convenience init() {
        self.init(storageLayout: .standard, deletionRunner: nil)
    }

    init(
        storageLayout: CaptureStorageLayout,
        deletionRunner: (any CaptureDeletionRunning)?
    ) {
        self.storageLayout = storageLayout
        self.deletionRunner = deletionRunner
            ?? SystemCaptureDeletionRunner(layout: storageLayout)
        super.init()
    }

    var needsTerminationPreparation: Bool {
        lifecycleTask != nil
            || state.blocksNormalTermination
            || deletionTask != nil
            || deletionState.blocksNormalTermination
    }

    var canStartCapture: Bool {
        state == .idle
            && lifecycleTask == nil
            && deletionTask == nil
            && !deletionState.blocksCaptureStart
    }

    var canDeleteLastCapture: Bool {
        guard state == .idle,
              lifecycleTask == nil,
              deletionTask == nil,
              let captureID = lastCaptureBundle?.captureID
        else { return false }
        return deletionLifecycle.canBegin(identifier: captureID)
    }

    var deletionIsRunning: Bool { deletionState.isRunning }
    var deletionRequiresRecovery: Bool { deletionState.requiresRecovery }

    private var deletionRecoveryKind: CaptureDeletionRecoveryKind? {
        guard case let .recoveryBlocked(_, kind) = deletionState else { return nil }
        return kind
    }

    // MARK: - Public API

    func startCapture() {
        guard canStartCapture else { return }

        let token = CaptureAttemptToken()
        let captureID = CaptureID(rawValue: token.rawValue)
        let callDate = Date()
        let youDestination = storageLayout.audioDestination(
            captureID: captureID,
            callDate: callDate,
            role: .you
        )
        let remoteDestination = storageLayout.audioDestination(
            captureID: captureID,
            callDate: callDate,
            role: .remote
        )
        let bridge = CaptureSCBridge(attemptToken: token) { [weak self] token, stream, error in
            Task { @MainActor [weak self] in
                await self?.systemSourceStopped(token: token, stream: stream, error: error)
            }
        }
        let attempt = CaptureAttempt(
            token: token,
            captureID: captureID,
            callDate: callDate,
            youDestination: youDestination,
            remoteDestination: remoteDestination,
            streamBridge: bridge
        )

        guard lifecycle.begin(token) else { return }
        currentAttempt = attempt
        incompleteCaptureURLs = []
        publishLifecycleState()
        statusMessage = "Starting…"

        lifecycleTask = Task { [weak self] in
            await self?.runCaptureSession(attempt)
        }
    }

    func stopCapture() {
        guard let attempt = currentAttempt, state == .recording else { return }
        requestTerminal(
            .save,
            for: attempt,
            status: "Stopping…"
        )
    }

    func retryIncompleteStop() {
        guard lifecycleTask != nil,
              let attempt = currentAttempt,
              state == .incompleteActive
        else { return }
        requestStopRetry(for: attempt)
    }

    /// The manager snapshots only the last completed capture's UUID. Paths and
    /// bundle contents are never caller authority for the deletion core.
    func deleteLastCapture() {
        guard state == .idle,
              lifecycleTask == nil,
              deletionTask == nil,
              let captureID = lastCaptureBundle?.captureID,
              let attempt = deletionLifecycle.begin(identifier: captureID)
        else { return }

        publishDeletionState()
        statusMessage = "Moving last capture to Trash…"
        let runner = deletionRunner
        deletionTask = Task { @MainActor [weak self] in
            let outcome = await runner.delete(captureID: attempt.identifier)
            guard let self else { return false }
            return self.finishDeletion(outcome, attempt: attempt)
        }
    }

    /// Await the one lifecycle task that owns startup, stop/save, source-failure
    /// cleanup, or termination cleanup. A stopping save keeps its first intent;
    /// starting/recording sessions are discarded before termination.
    func prepareForTermination() async -> Bool {
        if let task = deletionTask {
            statusMessage = "Finishing capture deletion before quitting…"
            guard await task.value else {
                statusMessage = deletionRecoveryStatus(
                    prefix: "Quit blocked",
                    kind: deletionRecoveryKind ?? .retryable
                )
                return false
            }
        }
        if let kind = deletionRecoveryKind {
            statusMessage = deletionRecoveryStatus(prefix: "Quit blocked", kind: kind)
            return false
        }

        if state == .incomplete {
            statusMessage = incompleteStatus(prefix: "Quit blocked")
            return false
        }

        guard let attempt = currentAttempt, let task = lifecycleTask else {
            return state == .idle
        }

        let stopGeneration: Int
        switch state {
        case .starting, .recording:
            guard requestTerminal(
                .discard,
                for: attempt,
                status: "Quitting — discarding unfinished capture…",
                completionStatus: "Unfinished capture discarded"
            ) else { return false }
            stopGeneration = attempt.stopGeneration
        case .stopping:
            // First terminal intent wins; observe the existing stop attempt.
            stopGeneration = attempt.stopGeneration
        case .incompleteActive:
            guard requestStopRetry(for: attempt) else { return false }
            stopGeneration = attempt.stopGeneration
        case .idle:
            return true
        case .incomplete:
            return false
        }

        guard await attempt.stopOutcome(for: stopGeneration) else {
            statusMessage = await activeStopFailureStatus(
                attempt: attempt,
                prefix: "Quit blocked"
            )
            return false
        }
        await task.value
        if state == .incomplete {
            statusMessage = incompleteStatus(prefix: "Quit blocked")
            return false
        }
        return state == .idle
    }

    // MARK: - Deletion lifecycle

    private func finishDeletion(
        _ outcome: CaptureDeletionRunnerOutcome,
        attempt: CaptureDeletionAttempt<CaptureID>
    ) -> Bool {
        guard deletionLifecycle.owns(attempt) else { return false }
        deletionTask = nil

        switch outcome {
        case let .complete(captureID):
            guard captureID == attempt.identifier,
                  lastCaptureBundle?.captureID == attempt.identifier
            else {
                _ = deletionLifecycle.settleFailure(.invalidResult, for: attempt)
                publishDeletionState()
                statusMessage = deletionRecoveryStatus(
                    prefix: "Deletion blocked",
                    kind: .invalidResult
                )
                return false
            }
            guard deletionLifecycle.settleComplete(attempt) else { return false }
            lastCaptureBundle = nil
            lastTranscriptURL = nil
            publishDeletionState()
            statusMessage = "Last capture moved to Trash"
            return true

        case let .failure(kind):
            guard deletionLifecycle.settleFailure(kind, for: attempt) else { return false }
            publishDeletionState()
            statusMessage = deletionRecoveryStatus(prefix: "Deletion blocked", kind: kind)
            return false
        }
    }

    // MARK: - One-task lifecycle

    private func runCaptureSession(_ attempt: CaptureAttempt) async {
        var terminalIntent: CaptureTerminalIntent

        do {
            try await beginCapture(attempt)
            try ensureCurrent(attempt)

            if lifecycle.sourcesStarted(for: attempt.token) {
                publishLifecycleState()
                statusMessage = "Recording…"
                terminalIntent = await attempt.nextTerminalIntent()
            } else if let requested = lifecycle.terminalIntent {
                terminalIntent = requested
            } else {
                requestTerminal(
                    .discard,
                    for: attempt,
                    status: "Capture ownership changed — discarding partial audio…",
                    completionStatus: "Stale capture attempt discarded"
                )
                terminalIntent = .discard
            }
        } catch {
            guard lifecycle.owns(attempt.token) else { return }
            if lifecycle.terminalIntent == nil {
                if error is CancellationError {
                    requestTerminal(
                        .discard,
                        for: attempt,
                        status: "Capture cancelled — discarding partial audio…",
                        completionStatus: "Capture cancelled; partial audio discarded"
                    )
                } else {
                    requestTerminal(
                        .discard,
                        for: attempt,
                        status: "Capture did not start: \(error.localizedDescription). Discarding partial audio…",
                        completionStatus: "Capture did not start: "
                            + "\(error.localizedDescription). Partial audio discarded"
                    )
                }
            }
            terminalIntent = lifecycle.terminalIntent ?? .discard
        }

        guard lifecycle.owns(attempt.token) else { return }

        let settlement = await completeTerminalOperation(
            attempt,
            intent: terminalIntent
        )

        guard lifecycle.owns(attempt.token) else { return }
        _ = lifecycle.settle(settlement, for: attempt.token)
        publishLifecycleState()

        switch settlement {
        case .complete:
            currentAttempt = nil
            if terminalIntent == .discard {
                statusMessage = attempt.terminalCompletionStatus ?? "Unfinished capture discarded"
            }
        case .incomplete:
            statusMessage = incompleteStatus(prefix: "Capture incomplete")
        }
        lifecycleTask = nil
    }

    @discardableResult
    private func requestTerminal(
        _ intent: CaptureTerminalIntent,
        for attempt: CaptureAttempt,
        status: String,
        completionStatus: String? = nil
    ) -> Bool {
        guard lifecycle.requestTerminal(intent, for: attempt.token) else { return false }
        publishLifecycleState()
        statusMessage = status
        attempt.terminalCompletionStatus = completionStatus
        attempt.beginStopAttempt()
        attempt.deliver(intent)
        return true
    }

    @discardableResult
    private func requestStopRetry(for attempt: CaptureAttempt) -> Bool {
        guard lifecycle.retryStop(for: attempt.token) else { return false }
        attempt.beginStopAttempt()
        publishLifecycleState()
        statusMessage = "Retrying system-stream shutdown…"
        attempt.deliverStopRetry()
        return true
    }

    // MARK: - Startup

    private func beginCapture(_ attempt: CaptureAttempt) async throws {
        try ensureStarting(attempt)
        try Task.checkCancellation()
        attempt.storageAuthorization = try capturePersistence.prepareForRecording(
            captureID: attempt.captureID,
            callDate: attempt.callDate,
            destinations: [attempt.youDestination, attempt.remoteDestination]
        )

        let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let micRecorder = try makeOwnedRecorder(
            attempt: attempt,
            url: attempt.youDestination.stagingURL,
            format: targetFormat
        )
        attempt.youRecorder = micRecorder
        try startMicCapture(attempt: attempt, recorder: micRecorder)

        try ensureStarting(attempt)
        try Task.checkCancellation()
        try await startSystemCapture(attempt: attempt, targetFormat: targetFormat)
        try ensureStarting(attempt)
        try Task.checkCancellation()
    }

    private func makeOwnedRecorder(
        attempt: CaptureAttempt,
        url: URL,
        format: AVAudioFormat
    ) throws -> AudioRecorder {
        try ensureStarting(attempt)
        guard let storageAuthorization = attempt.storageAuthorization else {
            throw CaptureStartError.storageAuthorizationMissing
        }
        try capturePersistence.revalidateStorageAuthorization(storageAuthorization)
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: url.path) else {
            throw CaptureStartError.audioDestinationExists(url.lastPathComponent)
        }

        do {
            try capturePersistence.revalidateStorageAuthorization(storageAuthorization)
            let recorder = try AudioRecorder(url: url, format: format)
            attempt.rememberPendingAudioURL(url)
            let ownership = try capturePersistence.captureAudioOwnership(
                at: url,
                storageAuthorization: storageAuthorization
            )
            attempt.rememberAudioOwnership(ownership)
            return recorder
        } catch {
            attempt.rememberPendingAudioURL(url)
            throw error
        }
    }

    private func ensureCurrent(_ attempt: CaptureAttempt) throws {
        guard currentAttempt === attempt, lifecycle.owns(attempt.token) else {
            throw CaptureStartError.staleAttempt
        }
    }

    private func ensureStarting(_ attempt: CaptureAttempt) throws {
        try ensureCurrent(attempt)
        guard lifecycle.state == .starting else {
            throw CaptureStartError.attemptStopping
        }
    }

    // MARK: - Microphone source

    private func startMicCapture(attempt: CaptureAttempt, recorder: AudioRecorder) throws {
        try ensureStarting(attempt)
        let engine = AVAudioEngine()
        attempt.audioEngine = engine
        try installMicTap(attempt: attempt, engine: engine, recorder: recorder)

        let token = attempt.token
        let engineIdentity = ObjectIdentifier(engine)
        attempt.audioEngineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restartMicAfterConfigurationChange(
                    token: token,
                    engineIdentity: engineIdentity
                )
            }
        }

        try engine.start()
    }

    private func installMicTap(
        attempt: CaptureAttempt,
        engine: AVAudioEngine,
        recorder: AudioRecorder
    ) throws {
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        let targetFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CaptureStartError.micConverter
        }

        engine.inputNode.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: inputFormat
        ) { buffer, _ in
            let count = AVAudioFrameCount(
                (Double(buffer.frameLength) * 16000 / inputFormat.sampleRate).rounded(.up)
            )
            guard count > 0,
                  let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: count)
            else { return }
            var conversionError: NSError?
            converter.convert(to: output, error: &conversionError) { _, status in
                status.pointee = .haveData
                return buffer
            }
            if conversionError == nil {
                recorder.append(output)
            }
        }
        attempt.micTapInstalled = true
    }

    private func restartMicAfterConfigurationChange(
        token: CaptureAttemptToken,
        engineIdentity: ObjectIdentifier
    ) {
        guard let attempt = currentAttempt,
              attempt.token == token,
              lifecycle.owns(token),
              state == .recording,
              let engine = attempt.audioEngine,
              ObjectIdentifier(engine) == engineIdentity,
              let recorder = attempt.youRecorder
        else { return }

        if attempt.micTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            attempt.micTapInstalled = false
        }
        engine.reset()

        do {
            try installMicTap(attempt: attempt, engine: engine, recorder: recorder)
            try engine.start()
        } catch {
            requestTerminal(
                .discard,
                for: attempt,
                status: "Microphone source failed: \(error.localizedDescription). Discarding capture…",
                completionStatus: "Microphone source failed: \(error.localizedDescription). Partial audio discarded"
            )
        }
    }

    private func stopMic(_ attempt: CaptureAttempt) -> (url: URL, duration: Double)? {
        if let observer = attempt.audioEngineObserver {
            NotificationCenter.default.removeObserver(observer)
            attempt.audioEngineObserver = nil
        }
        if attempt.micTapInstalled {
            attempt.audioEngine?.inputNode.removeTap(onBus: 0)
            attempt.micTapInstalled = false
        }
        attempt.audioEngine?.stop()
        attempt.audioEngine = nil

        let result = attempt.youRecorder?.finalize()
        attempt.youRecorder = nil
        return result
    }

    // MARK: - System-output source

    private func startSystemCapture(
        attempt: CaptureAttempt,
        targetFormat: AVAudioFormat
    ) async throws {
        try ensureStarting(attempt)
        let recorder = try makeOwnedRecorder(
            attempt: attempt,
            url: attempt.remoteDestination.stagingURL,
            format: targetFormat
        )

        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        try ensureStarting(attempt)
        try Task.checkCancellation()
        guard let display = content.displays.first else {
            throw CaptureStartError.noDisplay
        }

        let filter = SCContentFilter(
            display: display,
            excludingApplications: [],
            exceptingWindows: []
        )
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 16000
        config.channelCount = 1
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.width = 2
        config.height = 2

        let stream = SCStream(
            filter: filter,
            configuration: config,
            delegate: attempt.streamBridge
        )
        attempt.stream = stream
        let streamStopper = CaptureSCStreamStopper(stream: stream)
        attempt.streamShutdown = CaptureStreamShutdownCoordinator(
            stopOperation: {
                try await streamStopper.stop()
            },
            classifyError: { error in
                CaptureSCStreamStopErrorClassifier.classify(error)
            }
        )
        attempt.streamBridge.bind(stream: stream, recorder: recorder)
        do {
            try stream.addStreamOutput(
                attempt.streamBridge,
                type: .audio,
                sampleHandlerQueue: .global(qos: .userInitiated)
            )
            try await stream.startCapture()
        } catch {
            // A setup or start failure proves this attempt's stream never
            // became active; cleanup must not issue a redundant stop.
            attempt.systemStreamKnownStopped = true
            await attempt.streamShutdown?.confirmStopped()
            throw error
        }
    }

    private func systemSourceStopped(
        token: CaptureAttemptToken,
        stream: ObjectIdentifier,
        error: Error
    ) async {
        guard let attempt = currentAttempt,
              attempt.token == token,
              lifecycle.owns(token),
              let ownedStream = attempt.stream,
              ObjectIdentifier(ownedStream) == stream
        else { return }

        // didStopWithError is positive framework notification that this exact
        // attempt-bound stream stopped. Preserve the original save/discard
        // intent and let the coordinator's one-shot release path finish it.
        attempt.systemStreamKnownStopped = true
        await attempt.streamShutdown?.confirmStopped()

        switch state {
        case .starting, .recording:
            requestTerminal(
                .discard,
                for: attempt,
                status: "System-output source stopped: \(error.localizedDescription). Discarding capture…",
                completionStatus: "System-output source stopped: \(error.localizedDescription). Partial audio discarded"
            )
        case .incompleteActive:
            // Wake the owning terminal task. Its next coordinator call observes
            // `.stopped` and does not invoke SCStream.stopCapture() again.
            _ = requestStopRetry(for: attempt)
        case .stopping, .idle, .incomplete:
            break
        }
    }

    // MARK: - Terminal operations

    private func completeTerminalOperation(
        _ attempt: CaptureAttempt,
        intent: CaptureTerminalIntent
    ) async -> CaptureSettlement {
        let micResult = stopMic(attempt)

        while true {
            let generation = attempt.stopGeneration
            var stopped = await attemptSystemStop(attempt)
            if !stopped, attempt.systemStreamKnownStopped {
                await attempt.streamShutdown?.confirmStopped()
                stopped = true
            }
            attempt.reportStopOutcome(stopped, generation: generation)

            if stopped {
                let systemResult = await finalizeStoppedSystem(attempt)
                switch intent {
                case .save:
                    return finishAndPersist(
                        attempt,
                        micResult: micResult,
                        systemResult: systemResult
                    )
                case .discard:
                    return discardFinalized(attempt)
                }
            }

            guard lifecycle.stopFailed(for: attempt.token) else {
                markIncomplete(
                    attempt: attempt,
                    reason: "System-stream shutdown lost attempt ownership",
                    persistenceResidualURLs: []
                )
                return .incomplete
            }
            incompleteCaptureURLs = attempt.pendingAudioURLs.filter {
                FileManager.default.fileExists(atPath: $0.path)
            }
            publishLifecycleState()
            statusMessage = await activeStopFailureStatus(
                attempt: attempt,
                prefix: "System-stream shutdown failed"
            )
            await attempt.nextStopRetry()
        }
    }

    private func attemptSystemStop(_ attempt: CaptureAttempt) async -> Bool {
        guard let streamShutdown = attempt.streamShutdown else { return true }
        return await streamShutdown.attemptStop()
    }

    /// The SCStream and its bridge stay attached across every failed stop. This
    /// is the only path that releases and finalizes the system recorder, and it
    /// is called only after the injected framework boundary reports success.
    private func finalizeStoppedSystem(
        _ attempt: CaptureAttempt
    ) async -> (url: URL, duration: Double)? {
        if let streamShutdown = attempt.streamShutdown {
            guard await streamShutdown.claimResourceRelease() else { return nil }
        }
        let stream = attempt.stream
        let recorder = attempt.streamBridge.detachRecorder(for: stream)
        attempt.stream = nil
        attempt.streamShutdown = nil
        return recorder?.finalize()
    }

    private func finishAndPersist(
        _ attempt: CaptureAttempt,
        micResult: (url: URL, duration: Double)?,
        systemResult: (url: URL, duration: Double)?
    ) -> CaptureSettlement {

        var audioFiles: [CapturedAudioFile] = []
        if let (url, duration) = micResult {
            guard url.standardizedFileURL == attempt.youDestination.stagingURL.standardizedFileURL else {
                markIncomplete(
                    attempt: attempt,
                    reason: "Microphone recorder returned an unexpected staging path",
                    persistenceResidualURLs: []
                )
                return .incomplete
            }
            guard let ownership = attempt.audioOwnership(for: url) else {
                markIncomplete(
                    attempt: attempt,
                    reason: "Microphone output has no recorder-created ownership",
                    persistenceResidualURLs: [url]
                )
                return .incomplete
            }
            audioFiles.append(CapturedAudioFile(
                destination: attempt.youDestination,
                duration: duration,
                ownership: ownership
            ))
        }
        if let (url, duration) = systemResult {
            guard url.standardizedFileURL == attempt.remoteDestination.stagingURL.standardizedFileURL else {
                markIncomplete(
                    attempt: attempt,
                    reason: "System recorder returned an unexpected staging path",
                    persistenceResidualURLs: []
                )
                return .incomplete
            }
            guard let ownership = attempt.audioOwnership(for: url) else {
                markIncomplete(
                    attempt: attempt,
                    reason: "System output has no recorder-created ownership",
                    persistenceResidualURLs: [url]
                )
                return .incomplete
            }
            audioFiles.append(CapturedAudioFile(
                destination: attempt.remoteDestination,
                duration: duration,
                ownership: ownership
            ))
        }

        guard audioFiles.count == 2 else {
            markIncomplete(
                attempt: attempt,
                reason: "Both source files could not be finalized",
                persistenceResidualURLs: []
            )
            return .incomplete
        }

        guard let storageAuthorization = attempt.storageAuthorization else {
            markIncomplete(
                attempt: attempt,
                reason: "Capture storage authorization was lost",
                persistenceResidualURLs: []
            )
            return .incomplete
        }

        do {
            let bundle = try capturePersistence.persist(
                captureID: attempt.captureID,
                segments: [],
                audioFiles: audioFiles,
                callDate: attempt.callDate,
                remoteLabel: remoteLabel,
                storageAuthorization: storageAuthorization
            )
            lastCaptureBundle = bundle
            lastTranscriptURL = bundle.transcriptURL
            incompleteCaptureURLs = []
            statusMessage = "Saved → \(bundle.transcriptURL.lastPathComponent) (2 audio files)"
            return .complete
        } catch {
            let residualURLs = (error as? CapturePersistenceError)?.residualURLs ?? []
            markIncomplete(
                attempt: attempt,
                reason: "Transcript/index persistence failed: \(error.localizedDescription)",
                persistenceResidualURLs: residualURLs
            )
            return .incomplete
        }
    }

    private func discardFinalized(_ attempt: CaptureAttempt) -> CaptureSettlement {
        let cleanup = capturePersistence.discardCapturedAudio(
            ownerships: Array(attempt.audioOwnershipByURL.values),
            unownedURLs: attempt.unownedAudioURLs,
            storageAuthorization: attempt.storageAuthorization
        )
        guard cleanup.isComplete else {
            incompleteCaptureURLs = cleanup.residualURLs
            return .incomplete
        }
        incompleteCaptureURLs = []
        return .complete
    }

    private func markIncomplete(
        attempt: CaptureAttempt,
        reason: String,
        persistenceResidualURLs: [URL]
    ) {
        let fileManager = FileManager.default
        var paths = attempt.pendingAudioURLs.filter {
            fileManager.fileExists(atPath: $0.path)
        }
        paths.append(contentsOf: persistenceResidualURLs)
        incompleteCaptureURLs = uniqueURLs(paths)
        statusMessage = "\(reason). Recovery required: \(pathList(incompleteCaptureURLs))"
    }

    // MARK: - Presentation helpers

    private func publishLifecycleState() {
        state = lifecycle.state
    }

    private func publishDeletionState() {
        deletionState = deletionLifecycle.state
    }

    private func deletionRecoveryStatus(
        prefix: String,
        kind: CaptureDeletionRecoveryKind
    ) -> String {
        switch kind {
        case .notIndexed:
            return "\(prefix): the last capture is not indexed, so no deletion was confirmed. "
                + "Its identity remains available for recovery and a confirmed retry."
        case .retryable:
            return "\(prefix): capture/index identity is retained for retry; "
                + "some files may already be in Trash. Confirm Retry Move to Trash."
        case .reconciliationRequired:
            return "\(prefix): deletion could not be confirmed. "
                + "Capture/index identity is retained for retry; some files may already be in "
                + "Trash. Reconciliation and a confirmed retry are required."
        case .invalidResult:
            return "\(prefix): deletion returned an unexpected capture identity. "
                + "Capture/index identity is retained for retry; some files may already be in "
                + "Trash. Recovery is required."
        }
    }

    private func incompleteStatus(prefix: String) -> String {
        "\(prefix): recovery required for \(pathList(incompleteCaptureURLs))"
    }

    private func activeStopFailureStatus(
        attempt: CaptureAttempt,
        prefix: String
    ) async -> String {
        let failure = await attempt.streamShutdown?.failureDescription
            ?? "the framework returned an unknown stop error"
        return "\(prefix): \(failure). Capture remains active; retry shutdown. "
            + "Recovery paths: \(pathList(incompleteCaptureURLs))"
    }

    private func pathList(_ urls: [URL]) -> String {
        guard !urls.isEmpty else { return "capture files and asset index" }
        return urls.map(\.path).joined(separator: ", ")
    }

    private func uniqueURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }
}
