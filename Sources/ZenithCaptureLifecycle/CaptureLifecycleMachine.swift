import Foundation

public struct CaptureAttemptToken: Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

public enum CaptureLifecycleState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case stopping
    case incompleteActive
    case incomplete

    public var requiresVisibleHUD: Bool {
        switch self {
        case .starting, .recording, .stopping, .incompleteActive:
            return true
        case .idle, .incomplete:
            return false
        }
    }

    public var blocksNormalTermination: Bool {
        self != .idle
    }
}

public enum CaptureTerminalIntent: Equatable, Sendable {
    case save
    case discard
}

public enum CaptureSettlement: Equatable, Sendable {
    case complete
    case incomplete
}

/// Pure ownership and transition policy for one capture attempt at a time.
///
/// The attempt token is a generation boundary: stale callbacks cannot change the
/// current attempt, the first terminal intent wins, and the machine cannot return
/// to idle until the owning operation explicitly settles.
public struct CaptureLifecycleMachine: Sendable {
    public private(set) var state: CaptureLifecycleState = .idle
    public private(set) var attempt: CaptureAttemptToken?
    public private(set) var terminalIntent: CaptureTerminalIntent?

    public init() {}

    public func owns(_ token: CaptureAttemptToken) -> Bool {
        attempt == token
    }

    @discardableResult
    public mutating func begin(_ token: CaptureAttemptToken) -> Bool {
        guard state == .idle, attempt == nil else { return false }
        attempt = token
        terminalIntent = nil
        state = .starting
        return true
    }

    @discardableResult
    public mutating func sourcesStarted(for token: CaptureAttemptToken) -> Bool {
        guard owns(token), state == .starting, terminalIntent == nil else { return false }
        state = .recording
        return true
    }

    /// Accept only the first save/discard decision for the owning attempt.
    @discardableResult
    public mutating func requestTerminal(
        _ intent: CaptureTerminalIntent,
        for token: CaptureAttemptToken
    ) -> Bool {
        guard owns(token), terminalIntent == nil else { return false }
        guard state == .starting || state == .recording else { return false }
        terminalIntent = intent
        state = .stopping
        return true
    }

    /// A framework stop failed while the stream and recorder are still owned.
    /// Keep the attempt active and visible; it may only transition back to
    /// stopping through an explicit retry.
    @discardableResult
    public mutating func stopFailed(for token: CaptureAttemptToken) -> Bool {
        guard owns(token), state == .stopping, terminalIntent != nil else { return false }
        state = .incompleteActive
        return true
    }

    @discardableResult
    public mutating func retryStop(for token: CaptureAttemptToken) -> Bool {
        guard owns(token), state == .incompleteActive, terminalIntent != nil else { return false }
        state = .stopping
        return true
    }

    /// Settle the owning terminal operation. Incomplete persistence/cleanup stays
    /// owned and blocks a new attempt; only complete settlement releases to idle.
    @discardableResult
    public mutating func settle(
        _ settlement: CaptureSettlement,
        for token: CaptureAttemptToken
    ) -> Bool {
        guard owns(token), state == .stopping, terminalIntent != nil else { return false }
        switch settlement {
        case .complete:
            state = .idle
            attempt = nil
            terminalIntent = nil
        case .incomplete:
            state = .incomplete
        }
        return true
    }
}
