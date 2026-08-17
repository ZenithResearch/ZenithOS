import ZenithCaptureCore
import ZenithCaptureLifecycle

enum CaptureDeletionRunnerOutcome: Equatable, Sendable {
    case complete(captureID: CaptureID)
    case failure(CaptureDeletionRecoveryKind)
}

protocol CaptureDeletionRunning: Sendable {
    /// The capture UUID is the entire caller-supplied authority. The core loads
    /// its paths and relationships from the checked SQLite graph.
    func delete(captureID: CaptureID) async -> CaptureDeletionRunnerOutcome
}

/// Keeps synchronous SQLite and Trash work off the main actor. Raw core errors,
/// paths, and messages never cross this actor into presentation state.
actor SystemCaptureDeletionRunner: CaptureDeletionRunning {
    private let deletion: CaptureDeletion

    init(layout: CaptureStorageLayout = .standard) {
        deletion = CaptureDeletion(layout: layout)
    }

    func delete(captureID: CaptureID) -> CaptureDeletionRunnerOutcome {
        do {
            let result: CaptureDeletionResult = try deletion.delete(captureID: captureID)
            guard result.captureID == captureID,
                  result.removedRowCount == 3,
                  result.movedItems.count + result.alreadyMissingURLs.count == 3
            else {
                return .failure(.invalidResult)
            }
            return .complete(captureID: result.captureID)
        } catch let error as CaptureDeletionError {
            switch error.kind {
            case .notIndexed:
                return .failure(.notIndexed)
            case .retryable:
                return .failure(.retryable)
            case .reconciliationRequired:
                return .failure(.reconciliationRequired)
            }
        } catch {
            return .failure(.retryable)
        }
    }
}
