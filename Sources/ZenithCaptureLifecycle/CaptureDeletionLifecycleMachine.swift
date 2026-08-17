import Foundation

public enum CaptureDeletionRecoveryKind: Equatable, Sendable {
    case notIndexed
    case retryable
    case reconciliationRequired
    case invalidResult
}

public struct CaptureDeletionAttempt<Identifier>: Equatable, Sendable
where Identifier: Equatable & Sendable {
    public let generation: UUID
    public let identifier: Identifier

    public init(generation: UUID = UUID(), identifier: Identifier) {
        self.generation = generation
        self.identifier = identifier
    }
}

public enum CaptureDeletionLifecycleState<Identifier>: Equatable, Sendable
where Identifier: Equatable & Sendable {
    case idle
    case running(CaptureDeletionAttempt<Identifier>)
    case recoveryBlocked(
        CaptureDeletionAttempt<Identifier>,
        CaptureDeletionRecoveryKind
    )

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    public var requiresRecovery: Bool {
        if case .recoveryBlocked = self { return true }
        return false
    }

    public var blocksCaptureStart: Bool { self != .idle }
    public var blocksNormalTermination: Bool { self != .idle }
}

/// Orthogonal lifecycle for one destructive deletion at a time.
///
/// A generation binds asynchronous completion to the capture ID that was
/// confirmed. Failure retains that authority for an explicit, confirmed retry;
/// only the current generation may settle or change recovery state.
public struct CaptureDeletionLifecycleMachine<Identifier>: Sendable
where Identifier: Equatable & Sendable {
    public private(set) var state: CaptureDeletionLifecycleState<Identifier> = .idle

    public init() {}

    public func canBegin(identifier: Identifier) -> Bool {
        switch state {
        case .idle:
            return true
        case let .recoveryBlocked(attempt, _):
            return attempt.identifier == identifier
        case .running:
            return false
        }
    }

    @discardableResult
    public mutating func begin(
        identifier: Identifier,
        generation: UUID = UUID()
    ) -> CaptureDeletionAttempt<Identifier>? {
        guard canBegin(identifier: identifier) else { return nil }
        let attempt = CaptureDeletionAttempt(
            generation: generation,
            identifier: identifier
        )
        state = .running(attempt)
        return attempt
    }

    public func owns(_ attempt: CaptureDeletionAttempt<Identifier>) -> Bool {
        guard case let .running(current) = state else { return false }
        return current == attempt
    }

    @discardableResult
    public mutating func settleComplete(
        _ attempt: CaptureDeletionAttempt<Identifier>
    ) -> Bool {
        guard owns(attempt) else { return false }
        state = .idle
        return true
    }

    @discardableResult
    public mutating func settleFailure(
        _ kind: CaptureDeletionRecoveryKind,
        for attempt: CaptureDeletionAttempt<Identifier>
    ) -> Bool {
        guard owns(attempt) else { return false }
        state = .recoveryBlocked(attempt, kind)
        return true
    }
}
