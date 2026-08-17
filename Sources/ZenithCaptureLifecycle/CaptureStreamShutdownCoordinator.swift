import Foundation

public enum CaptureStreamShutdownState: Equatable, Sendable {
    case active
    case stopping
    case retryableFailure
    case stopped
}

public enum CaptureStreamStopErrorDisposition: Equatable, Sendable {
    /// The framework error proves that the stream is already stopped or never
    /// started, so releasing its attempt-bound resources is safe.
    case confirmedStopped

    /// The error does not prove that capture ended. Keep every resource bound
    /// to the attempt and require another shutdown attempt.
    case retryableFailure
}

/// Testable boundary around `SCStream.stopCapture()`.
///
/// An unclassified thrown framework error remains retryable and never becomes
/// `stopped`. An adapter may classify only errors that prove the stream already
/// stopped or never started. Callers may detach/finalize the bound recorder
/// only after this coordinator reports success and `state == .stopped`.
public actor CaptureStreamShutdownCoordinator {
    public typealias StopOperation = @Sendable () async throws -> Void
    public typealias ErrorClassifier = @Sendable (Error) -> CaptureStreamStopErrorDisposition

    public private(set) var state: CaptureStreamShutdownState = .active
    public private(set) var failureDescription: String?
    public private(set) var resourcesReleased = false

    public var canReleaseResources: Bool {
        state == .stopped && !resourcesReleased
    }

    private let stopOperation: StopOperation
    private let classifyError: ErrorClassifier

    public init(
        stopOperation: @escaping StopOperation,
        classifyError: @escaping ErrorClassifier = { _ in .retryableFailure }
    ) {
        self.stopOperation = stopOperation
        self.classifyError = classifyError
    }

    @discardableResult
    public func attemptStop() async -> Bool {
        if state == .stopped { return true }
        guard state != .stopping else { return false }

        state = .stopping
        do {
            try await stopOperation()
            failureDescription = nil
            state = .stopped
            return true
        } catch {
            // The actor is re-entrant while awaiting the framework. A delegate
            // did-stop notification may have confirmed shutdown meanwhile.
            if state == .stopped { return true }

            if classifyError(error) == .confirmedStopped {
                failureDescription = nil
                state = .stopped
                return true
            }

            failureDescription = error.localizedDescription
            state = .retryableFailure
            return false
        }
    }

    /// Record positive out-of-band knowledge such as an SCStream delegate
    /// did-stop notification or a start operation that definitively failed.
    /// This authorizes the existing one-shot release path but does not itself
    /// detach or finalize any attempt-bound resource.
    public func confirmStopped() {
        failureDescription = nil
        state = .stopped
    }

    /// One-shot authorization for the manager to detach/finalize its stream
    /// recorder. A failed or in-flight stop can never grant release.
    public func claimResourceRelease() -> Bool {
        guard canReleaseResources else { return false }
        resourcesReleased = true
        return true
    }
}
