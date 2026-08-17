import Foundation
import SQLite3
import Darwin

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct CaptureAudioRegistrationDraft: Equatable, Sendable {
    public let path: String
    public let role: CaptureAudioRole
    public let duration: Double

    public init(path: String, role: CaptureAudioRole, duration: Double) {
        self.path = path
        self.role = role
        self.duration = duration
    }
}

public struct CaptureRegistrationDraft: Equatable, Sendable {
    public let captureID: CaptureID
    public let transcriptPath: String
    public let createdAt: String
    public let audio: [CaptureAudioRegistrationDraft]

    public init(
        captureID: CaptureID,
        transcriptPath: String,
        createdAt: String,
        audio: [CaptureAudioRegistrationDraft]
    ) {
        self.captureID = captureID
        self.transcriptPath = transcriptPath
        self.createdAt = createdAt
        self.audio = audio
    }
}

public struct CaptureRegistration: Equatable, Sendable {
    public let transcriptAssetID: Int64
    public let audioAssetIDs: [Int64]

    public init(transcriptAssetID: Int64, audioAssetIDs: [Int64]) {
        self.transcriptAssetID = transcriptAssetID
        self.audioAssetIDs = audioAssetIDs
    }

    fileprivate var allAssetIDs: [Int64] {
        [transcriptAssetID] + audioAssetIDs
    }
}

public enum CaptureRegistrationOutcome {
    case committed(CaptureRegistration)
    case committedAfterReportedError(CaptureRegistration, detail: String)
    case notCommitted(detail: String)
    case indeterminate(CaptureRegistration?, detail: String)
}

public struct StoredCaptureAsset: Equatable, Sendable {
    public let id: Int64
    public let captureID: CaptureID?
    public let type: String
    public let path: String
    public let createdAt: String
    public let source: String
    public let role: CaptureAudioRole?
    public let status: String
    public let relatedNote: String?
    public let duration: Double?
    public let summary: String?
    public let relatedAssetIDs: [Int64]

    public init(
        id: Int64,
        captureID: CaptureID?,
        type: String,
        path: String,
        createdAt: String,
        source: String,
        role: CaptureAudioRole?,
        status: String,
        relatedNote: String?,
        duration: Double?,
        summary: String?,
        relatedAssetIDs: [Int64]
    ) {
        self.id = id
        self.captureID = captureID
        self.type = type
        self.path = path
        self.createdAt = createdAt
        self.source = source
        self.role = role
        self.status = status
        self.relatedNote = relatedNote
        self.duration = duration
        self.summary = summary
        self.relatedAssetIDs = relatedAssetIDs
    }
}

public protocol CaptureAssetStoring: AnyObject {
    var databaseURL: URL { get }

    func registerCapture(
        _ draft: CaptureRegistrationDraft,
        publishFiles: () throws -> Void
    ) throws -> CaptureRegistrationOutcome
}

public struct AssetStoreError: LocalizedError, Sendable {
    public let operation: String
    public let sqliteCode: Int32
    public let detail: String

    public init(operation: String, sqliteCode: Int32, detail: String) {
        self.operation = operation
        self.sqliteCode = sqliteCode
        self.detail = detail
    }

    public var errorDescription: String? {
        "SQLite \(operation) failed (\(sqliteCode)): \(detail)"
    }
}

struct AssetStoreFaultHooks {
    var beforeCommit: (() throws -> Void)?
    var afterSuccessfulCommit: ((OpaquePointer?) throws -> Void)?
    var beforeRollback: (() throws -> Void)?

    init(
        beforeCommit: (() throws -> Void)? = nil,
        afterSuccessfulCommit: ((OpaquePointer?) throws -> Void)? = nil,
        beforeRollback: (() throws -> Void)? = nil
    ) {
        self.beforeCommit = beforeCommit
        self.afterSuccessfulCommit = afterSuccessfulCommit
        self.beforeRollback = beforeRollback
    }

    static let none = AssetStoreFaultHooks()
}

/// Checked SQLite capture index. Legacy rows remain valid with a NULL
/// `capture_id`; every newly persisted capture uses the attempt UUID.
public final class AssetStore: CaptureAssetStoring, CaptureDeletionStoring {
    public static let supportedSchemaVersion: Int32 = 1
    public let databaseURL: URL

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private let faultHooks: AssetStoreFaultHooks
    private let authorization: CaptureDatabaseAuthorization
    private var openedDatabaseIdentity: CaptureFileIdentity?

    public convenience init(
        databaseURL: URL,
        authorization: CaptureDatabaseAuthorization
    ) throws {
        try self.init(
            databaseURL: databaseURL,
            authorization: authorization,
            faultHooks: .none
        )
    }

    /// Opens an already-existing database without `SQLITE_OPEN_CREATE` for a
    /// destructive operation.
    public convenience init(
        existingDatabaseURL: URL,
        authorization: CaptureDatabaseAuthorization
    ) throws {
        try self.init(
            databaseURL: existingDatabaseURL,
            authorization: authorization,
            faultHooks: .none,
            requireExistingDatabase: true,
            migrateIfNeeded: false
        )
    }

    init(
        databaseURL: URL,
        authorization: CaptureDatabaseAuthorization,
        faultHooks: AssetStoreFaultHooks,
        requireExistingDatabase: Bool = false,
        migrateIfNeeded: Bool = true
    ) throws {
        self.databaseURL = databaseURL.standardizedFileURL
        self.faultHooks = faultHooks
        self.authorization = authorization

        let canonicalDatabasePath = try Self.validateDatabaseAuthorization(
            databaseURL: self.databaseURL,
            authorization: authorization,
            requireDatabaseFile: requireExistingDatabase
        )

        var openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW
        if !requireExistingDatabase { openFlags |= SQLITE_OPEN_CREATE }
        let result = sqlite3_open_v2(
            canonicalDatabasePath,
            &db,
            openFlags,
            nil
        )
        guard result == SQLITE_OK else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) }
                ?? "database could not be opened"
            if let db { sqlite3_close(db) }
            db = nil
            throw AssetStoreError(operation: "open", sqliteCode: result, detail: detail)
        }

        do {
            _ = try Self.validateDatabaseAuthorization(
                databaseURL: self.databaseURL,
                authorization: authorization,
                requireDatabaseFile: true
            )
            openedDatabaseIdentity = try Self.regularFileIdentity(at: self.databaseURL)
        } catch {
            if let db { sqlite3_close(db) }
            db = nil
            throw error
        }

        do {
            if migrateIfNeeded {
                try migrateSchema()
            } else {
                try validateExistingDeletionSchema()
            }
            try validateOpenedDatabaseAuthorization()
        } catch {
            if let db { sqlite3_close(db) }
            db = nil
            throw error
        }
    }

    public func registerCapture(
        _ draft: CaptureRegistrationDraft,
        publishFiles: () throws -> Void
    ) throws -> CaptureRegistrationOutcome {
        lock.lock()
        defer { lock.unlock() }

        guard draft.audio.count == CaptureAudioRole.allCases.count,
              Set(draft.audio.map(\.role)) == Set(CaptureAudioRole.allCases),
              draft.audio.allSatisfy({ $0.duration.isFinite && $0.duration >= 0 })
        else {
            return .notCommitted(
                detail: "capture registration requires one finite you and one finite remote row"
            )
        }
        try validateOpenedDatabaseAuthorization()
        try execute("BEGIN IMMEDIATE", operation: "begin capture transaction")
        var registration: CaptureRegistration?
        do {
            if try captureRowCount(draft.captureID) != 0 {
                let detail = "capture ID \(draft.captureID) is already registered"
                do {
                    try faultHooks.beforeRollback?()
                    try execute("ROLLBACK", operation: "rollback reused capture ID")
                    return .notCommitted(detail: detail)
                } catch {
                    return .indeterminate(
                        nil,
                        detail: "\(detail); rollback failed: \(error.localizedDescription)"
                    )
                }
            }

            let audioIDs = try draft.audio.map { audio in
                try insertAsset(
                    captureID: draft.captureID,
                    type: "audio",
                    path: audio.path,
                    createdAt: draft.createdAt,
                    role: audio.role,
                    status: "transcribed",
                    relatedNote: draft.transcriptPath,
                    relatedAssetIDs: [],
                    duration: audio.duration
                )
            }
            let transcriptID = try insertAsset(
                captureID: draft.captureID,
                type: "transcript",
                path: draft.transcriptPath,
                createdAt: draft.createdAt,
                role: nil,
                status: "unprocessed",
                relatedNote: draft.transcriptPath,
                relatedAssetIDs: audioIDs,
                duration: nil
            )
            for audioID in audioIDs {
                try updateRelatedAssetIDs([transcriptID], assetID: audioID)
            }
            registration = CaptureRegistration(
                transcriptAssetID: transcriptID,
                audioAssetIDs: audioIDs
            )

            try publishFiles()
            try faultHooks.beforeCommit?()
            try execute("COMMIT", operation: "commit capture transaction")
            try validateOpenedDatabaseAuthorization()
            do {
                try faultHooks.afterSuccessfulCommit?(db)
            } catch {
                return reconcileCommitError(
                    error,
                    draft: draft,
                    registration: registration
                )
            }
            return .committed(registration!)
        } catch {
            return reconcileCommitError(
                error,
                draft: draft,
                registration: registration
            )
        }
    }

    public func records(captureID: CaptureID? = nil) throws -> [StoredCaptureAsset] {
        lock.lock()
        defer { lock.unlock() }
        if let captureID {
            return try queryRecords(
                whereClause: "capture_id = ?",
                bind: { try self.bindText(captureID.description, to: $0, index: 1) }
            )
        }
        return try queryRecords(whereClause: nil, bind: { _ in })
    }

    func deleteCapture(
        _ captureID: CaptureID,
        validateStorage: () throws -> Void,
        disposeFiles: ([StoredCaptureAsset]) -> CaptureDeletionFileDisposition
    ) throws -> CaptureDeletionStoreOutcome {
        lock.lock()
        defer { lock.unlock() }

        try validateOpenedDatabaseAuthorization()
        try execute("BEGIN IMMEDIATE", operation: "begin capture deletion transaction")

        let lockedSnapshot: DeletionDatabaseSnapshot
        do {
            lockedSnapshot = try strictDeletionSnapshot(captureID)
        } catch {
            return rollbackDeletionFailure(
                error,
                snapshot: nil,
                files: CaptureDeletionFileDisposition()
            )
        }
        let snapshot = lockedSnapshot.targetRows

        guard !snapshot.isEmpty else {
            do {
                try execute("COMMIT", operation: "commit absent capture deletion")
                try validateOpenedDatabaseAuthorization()
                return .notIndexed
            } catch {
                return reconcileDeletionError(
                    error,
                    captureID: captureID,
                    snapshot: [],
                    externalRawRows: lockedSnapshot.externalRawRows,
                    files: CaptureDeletionFileDisposition()
                )
            }
        }

        var files = disposeFiles(snapshot)
        do {
            try validateStorage()
        } catch {
            files = filesMarkingStorageChange(files, error: error)
            return rollbackDeletionFailure(error, snapshot: snapshot, files: files)
        }
        let expectedPaths = snapshot.map(\.path)
        let completionIsExact = files.completedStoredPaths.count == expectedPaths.count
            && Set(files.completedStoredPaths).count == files.completedStoredPaths.count
            && Set(files.completedStoredPaths) == Set(expectedPaths)
        let completedURLs = files.movedItems.map(\.originalURL)
            + files.alreadyMissingURLs
        let completionEvidenceIsUnique = completedURLs.count == snapshot.count
            && Set(completedURLs.map(\.standardizedFileURL)).count == completedURLs.count
        guard files.failures.isEmpty,
              !files.storageAuthorizationChanged,
              completionIsExact,
              completionEvidenceIsUnique
        else {
            let dispositionDetail: String
            if files.storageAuthorizationChanged {
                dispositionDetail = "file disposition reports changed storage authorization"
            } else if files.failures.isEmpty {
                dispositionDetail = "file disposition did not prove every locked snapshot path exactly once"
            } else {
                dispositionDetail = files.failures.map { "\($0.path): \($0.detail)" }
                    .joined(separator: "; ")
            }
            return rollbackDeletionFailure(
                AssetStoreError(
                    operation: "dispose capture files",
                    sqliteCode: SQLITE_ABORT,
                    detail: dispositionDetail
                ),
                snapshot: snapshot,
                files: files
            )
        }

        do {
            try validateOpenedDatabaseAuthorization()
            try deleteCaptureRows(captureID, snapshot: snapshot)
            guard try captureRowCount(captureID) == 0 else {
                throw deletionCorruption("capture rows remain after checked deletion")
            }
            guard try rawExternalRows(captureID) == lockedSnapshot.externalRawRows else {
                throw deletionCorruption("capture deletion changed unrelated or legacy rows")
            }
            try validateStorage()
            try validateOpenedDatabaseAuthorization()
            try faultHooks.beforeCommit?()
            try execute("COMMIT", operation: "commit capture deletion")
            try validateOpenedDatabaseAuthorization()
            do {
                try faultHooks.afterSuccessfulCommit?(db)
            } catch {
                return reconcileDeletionError(
                    error,
                    captureID: captureID,
                    snapshot: snapshot,
                    externalRawRows: lockedSnapshot.externalRawRows,
                    files: files
                )
            }
            return .committed(removedRowCount: snapshot.count, files: files)
        } catch {
            let reconciliationFiles = error is CaptureDeletionStorageValidationError
                ? filesMarkingStorageChange(files, error: error)
                : files
            return reconcileDeletionError(
                error,
                captureID: captureID,
                snapshot: snapshot,
                externalRawRows: lockedSnapshot.externalRawRows,
                files: reconciliationFiles
            )
        }
    }

    public func schemaVersion() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return try readUserVersion()
    }

    private enum ReconciledRows {
        case absent
        case exact
        case mixed(String)
    }

    private struct DeletionDatabaseSnapshot {
        let targetRows: [StoredCaptureAsset]
        let externalRawRows: [[String]]
    }

    private func filesMarkingStorageChange(
        _ files: CaptureDeletionFileDisposition,
        error: Error
    ) -> CaptureDeletionFileDisposition {
        let storagePaths = (error as? CaptureDeletionStorageValidationError)?.failedPaths
            ?? [databaseURL.deletingLastPathComponent().path]
        return CaptureDeletionFileDisposition(
            movedItems: files.movedItems,
            alreadyMissingURLs: files.alreadyMissingURLs,
            failures: files.failures + storagePaths.map {
                CaptureDeletionFileFailure(
                    path: $0,
                    detail: "storage authorization changed after file disposal: \(error.localizedDescription)"
                )
            },
            completedStoredPaths: files.completedStoredPaths,
            storageAuthorizationChanged: true
        )
    }

    private func strictDeletionSnapshot(
        _ captureID: CaptureID
    ) throws -> DeletionDatabaseSnapshot {
        let rows = try queryRecords(
            whereClause: "capture_id = ?",
            bind: { try self.bindText(captureID.description, to: $0, index: 1) }
        )
        guard !rows.isEmpty else {
            return DeletionDatabaseSnapshot(
                targetRows: [],
                externalRawRows: try rawExternalRows(captureID)
            )
        }

        guard rows.count == 3,
              Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ $0.id > 0 && $0.captureID == captureID }),
              Set(rows.map(\.path)).count == rows.count,
              rows.allSatisfy({ !$0.path.isEmpty })
        else {
            throw deletionCorruption("capture must contain three unique UUID-bound rows")
        }
        guard let transcript = rows.first(where: { $0.type == "transcript" }),
              rows.filter({ $0.type == "transcript" }).count == 1
        else {
            throw deletionCorruption("capture must contain exactly one transcript row")
        }
        let audio = rows.filter { $0.type == "audio" }
        guard audio.count == CaptureAudioRole.allCases.count,
              Set(audio.compactMap(\.role)) == Set(CaptureAudioRole.allCases),
              audio.allSatisfy({ $0.role != nil }),
              rows.allSatisfy({ $0.type == "transcript" || $0.type == "audio" })
        else {
            throw deletionCorruption("capture must contain exactly one you and one remote audio row")
        }

        let audioIDs = audio.map(\.id)
        let timestampFormatter = ISO8601DateFormatter()
        let parsedTimestamp = timestampFormatter.date(from: transcript.createdAt)
        guard transcript.source == "facetime",
              !transcript.createdAt.isEmpty,
              parsedTimestamp.map({ timestampFormatter.string(from: $0) })
                == transcript.createdAt,
              transcript.role == nil,
              transcript.status == "unprocessed",
              transcript.relatedNote == transcript.path,
              transcript.duration == nil,
              transcript.summary == nil,
              transcript.relatedAssetIDs.count == audioIDs.count,
              Set(transcript.relatedAssetIDs) == Set(audioIDs),
              audio.allSatisfy({ row in
                  row.source == "facetime"
                      && row.status == "transcribed"
                      && row.relatedNote == transcript.path
                      && row.relatedAssetIDs == [transcript.id]
                      && row.summary == nil
                      && row.duration?.isFinite == true
                      && row.duration! >= 0
                      && row.duration! <= 7 * 24 * 60 * 60
                      && row.createdAt == transcript.createdAt
              })
        else {
            throw deletionCorruption("capture metadata or relationships are malformed or unsupported")
        }

        let targetIDs = Set(rows.map(\.id))
        let targetPaths = Set(rows.map(\.path))
        let external = try queryRecords(
            whereClause: "capture_id IS NULL OR capture_id <> ?",
            bind: { try self.bindText(captureID.description, to: $0, index: 1) }
        )
        guard external.allSatisfy({ row in
            !targetPaths.contains(row.path)
                && row.relatedNote.map({ !targetPaths.contains($0) }) != false
                && targetIDs.isDisjoint(with: row.relatedAssetIDs)
        }) else {
            throw deletionCorruption("another asset row references the requested capture")
        }
        return DeletionDatabaseSnapshot(
            targetRows: rows,
            externalRawRows: try rawExternalRows(captureID)
        )
    }

    private func rawExternalRows(_ captureID: CaptureID) throws -> [[String]] {
        let quotedColumns = [
            "id", "capture_id", "type", "path", "created_at", "source",
            "speaker", "status", "related_note", "duration_seconds", "summary",
            "related_asset_ids",
        ].map { "quote(\($0))" }.joined(separator: ", ")
        let statement = try prepare(
            "SELECT \(quotedColumns) FROM assets "
                + "WHERE capture_id IS NULL OR capture_id <> ? ORDER BY id",
            operation: "prepare unrelated row snapshot"
        )
        defer { sqlite3_finalize(statement) }
        try bindText(captureID.description, to: statement, index: 1)
        var rows: [[String]] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else {
                throw sqliteError(operation: "snapshot unrelated rows", code: result)
            }
            rows.append((0..<12).map { requiredText(statement, column: Int32($0)) })
        }
    }

    private func deleteCaptureRows(
        _ captureID: CaptureID,
        snapshot: [StoredCaptureAsset]
    ) throws {
        let placeholders = snapshot.map { _ in "?" }.joined(separator: ", ")
        let statement = try prepare(
            "DELETE FROM assets WHERE capture_id = ? AND id IN (\(placeholders))",
            operation: "prepare capture row deletion"
        )
        defer { sqlite3_finalize(statement) }
        try bindText(captureID.description, to: statement, index: 1)
        for (offset, row) in snapshot.enumerated() {
            try bindInt64(row.id, to: statement, index: Int32(offset + 2))
        }
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw sqliteError(operation: "delete capture rows", code: result)
        }
        guard sqlite3_changes(db) == snapshot.count else {
            throw AssetStoreError(
                operation: "verify capture row deletion",
                sqliteCode: SQLITE_CORRUPT,
                detail: "expected \(snapshot.count) deleted rows, got \(sqlite3_changes(db))"
            )
        }
    }

    private func rollbackDeletionFailure(
        _ error: Error,
        snapshot: [StoredCaptureAsset]?,
        files: CaptureDeletionFileDisposition
    ) -> CaptureDeletionStoreOutcome {
        let original = error.localizedDescription
        do {
            try faultHooks.beforeRollback?()
            try execute("ROLLBACK", operation: "rollback capture deletion")
        } catch let rollbackError {
            return .reconciliationRequired(
                files: files,
                detail: "\(original); rollback failed: \(rollbackError.localizedDescription)"
            )
        }
        do {
            try validateOpenedDatabaseAuthorization()
        } catch {
            return .reconciliationRequired(
                files: files,
                detail: "\(original); storage authorization changed: \(error.localizedDescription)"
            )
        }
        guard let snapshot else {
            if files.storageAuthorizationChanged {
                return .reconciliationRequired(
                    files: files,
                    detail: "\(original); filesystem storage authorization changed"
                )
            }
            return .notCommitted(files: files, detail: original)
        }
        do {
            let current = try queryRecords(
                whereClause: "capture_id = ?",
                bind: { statement in
                    try self.bindText(
                        snapshot.first?.captureID?.description ?? "",
                        to: statement,
                        index: 1
                    )
                }
            )
            guard current == snapshot else {
                return .reconciliationRequired(
                    files: files,
                    detail: "\(original); rows changed while rolling back"
                )
            }
            if files.storageAuthorizationChanged {
                return .reconciliationRequired(
                    files: files,
                    detail: "\(original); filesystem storage authorization changed"
                )
            }
            return .notCommitted(files: files, detail: original)
        } catch {
            return .reconciliationRequired(
                files: files,
                detail: "\(original); database rollback reconciliation failed: \(error.localizedDescription)"
            )
        }
    }

    private func reconcileDeletionError(
        _ error: Error,
        captureID: CaptureID,
        snapshot: [StoredCaptureAsset],
        externalRawRows: [[String]],
        files: CaptureDeletionFileDisposition
    ) -> CaptureDeletionStoreOutcome {
        let original = error.localizedDescription
        if sqlite3_get_autocommit(db) == 0 {
            do {
                try faultHooks.beforeRollback?()
                try execute("ROLLBACK", operation: "rollback capture deletion")
            } catch let rollbackError {
                return .reconciliationRequired(
                    files: files,
                    detail: "\(original); rollback failed: \(rollbackError.localizedDescription)"
                )
            }
        }

        do {
            try validateOpenedDatabaseAuthorization()
            let current = try queryRecords(
                whereClause: "capture_id = ?",
                bind: { try self.bindText(captureID.description, to: $0, index: 1) }
            )
            guard try rawExternalRows(captureID) == externalRawRows
            else {
                return .reconciliationRequired(
                    files: files,
                    detail: "\(original); unrelated or legacy rows changed during deletion"
                )
            }
            if files.storageAuthorizationChanged {
                return .reconciliationRequired(
                    files: files,
                    detail: "\(original); filesystem storage authorization changed"
                )
            }
            if current.isEmpty {
                if snapshot.isEmpty { return .notIndexed }
                return .committedAfterReportedError(
                    removedRowCount: snapshot.count,
                    files: files,
                    detail: original
                )
            }
            if current == snapshot {
                return .notCommitted(files: files, detail: original)
            }
            return .reconciliationRequired(
                files: files,
                detail: "\(original); capture rows are partial or differ from the locked snapshot"
            )
        } catch {
            return .reconciliationRequired(
                files: files,
                detail: "\(original); database reconciliation failed: \(error.localizedDescription)"
            )
        }
    }

    private func deletionCorruption(_ detail: String) -> AssetStoreError {
        AssetStoreError(
            operation: "authorize capture deletion",
            sqliteCode: SQLITE_CORRUPT,
            detail: detail
        )
    }

    private func reconcileCommitError(
        _ error: Error,
        draft: CaptureRegistrationDraft,
        registration: CaptureRegistration?
    ) -> CaptureRegistrationOutcome {
        let original = error.localizedDescription
        let wasAutoCommit = sqlite3_get_autocommit(db) != 0
        if !wasAutoCommit {
            do {
                try faultHooks.beforeRollback?()
                try execute("ROLLBACK", operation: "rollback capture transaction")
            } catch {
                return .indeterminate(
                    registration,
                    detail: "\(original); rollback failed: \(error.localizedDescription)"
                )
            }
        }

        do {
            switch try reconcileRows(draft: draft, registration: registration) {
            case .absent:
                return .notCommitted(detail: original)
            case .exact:
                guard let registration else {
                    return .indeterminate(
                        nil,
                        detail: "\(original); rows exist without complete inserted IDs"
                    )
                }
                return .committedAfterReportedError(registration, detail: original)
            case let .mixed(detail):
                return .indeterminate(registration, detail: "\(original); \(detail)")
            }
        } catch {
            return .indeterminate(
                registration,
                detail: "\(original); database reconciliation failed: \(error.localizedDescription)"
            )
        }
    }

    private func reconcileRows(
        draft: CaptureRegistrationDraft,
        registration: CaptureRegistration?
    ) throws -> ReconciledRows {
        let rows: [StoredCaptureAsset]
        if let registration {
            let ids = registration.allAssetIDs.map(String.init).joined(separator: ",")
            rows = try queryRecords(
                whereClause: "capture_id = ? OR id IN (\(ids))",
                bind: { try self.bindText(draft.captureID.description, to: $0, index: 1) }
            )
        } else {
            rows = try queryRecords(
                whereClause: "capture_id = ?",
                bind: { try self.bindText(draft.captureID.description, to: $0, index: 1) }
            )
        }
        guard !rows.isEmpty else { return .absent }
        guard let registration else {
            return .mixed("capture rows exist without a complete registration")
        }
        guard rows.count == 3,
              Set(rows.map(\.id)) == Set(registration.allAssetIDs),
              rows.allSatisfy({ $0.captureID == draft.captureID })
        else {
            return .mixed("capture row count, IDs, or capture UUID differ")
        }

        guard let transcript = rows.first(where: { $0.id == registration.transcriptAssetID }),
              transcript.type == "transcript",
              transcript.path == draft.transcriptPath,
              transcript.createdAt == draft.createdAt,
              transcript.source == "facetime",
              transcript.role == nil,
              transcript.status == "unprocessed",
              transcript.relatedNote == draft.transcriptPath,
              transcript.duration == nil,
              transcript.summary == nil,
              transcript.relatedAssetIDs == registration.audioAssetIDs
        else {
            return .mixed("transcript row does not match the expected registration")
        }
        guard registration.audioAssetIDs.count == draft.audio.count else {
            return .mixed("audio registration count differs")
        }
        for (assetID, expected) in zip(registration.audioAssetIDs, draft.audio) {
            guard let row = rows.first(where: { $0.id == assetID }),
                  row.type == "audio",
                  row.path == expected.path,
                  row.createdAt == draft.createdAt,
                  row.source == "facetime",
                  row.role == expected.role,
                  row.status == "transcribed",
                  row.relatedNote == draft.transcriptPath,
                  row.duration == expected.duration,
                  row.summary == nil,
                  row.relatedAssetIDs == [registration.transcriptAssetID]
            else {
                return .mixed("audio row \(assetID) does not match its expected registration")
            }
        }
        return .exact
    }

    private func migrateSchema() throws {
        lock.lock()
        defer { lock.unlock() }

        try execute("BEGIN IMMEDIATE", operation: "begin schema migration")
        do {
            let version = try readUserVersion()
            guard version <= Self.supportedSchemaVersion else {
                throw AssetStoreError(
                    operation: "migrate schema",
                    sqliteCode: SQLITE_MISMATCH,
                    detail: "database user_version \(version) is newer than supported "
                        + "version \(Self.supportedSchemaVersion)"
                )
            }
            try execute(
                """
                CREATE TABLE IF NOT EXISTS assets (
                    id                INTEGER PRIMARY KEY AUTOINCREMENT,
                    capture_id        TEXT,
                    type              TEXT    NOT NULL,
                    path              TEXT    NOT NULL UNIQUE,
                    created_at        TEXT    NOT NULL,
                    source            TEXT    NOT NULL DEFAULT '',
                    speaker           TEXT,
                    status            TEXT    NOT NULL DEFAULT 'raw',
                    related_note      TEXT,
                    related_asset_ids TEXT    NOT NULL DEFAULT '[]',
                    duration_seconds  REAL,
                    summary           TEXT
                )
                """,
                operation: "create assets table"
            )
            let columns = try columnNames(in: "assets")
            if version == 0, !columns.contains("capture_id") {
                try execute(
                    "ALTER TABLE assets ADD COLUMN capture_id TEXT",
                    operation: "add capture_id column"
                )
            } else if version == Self.supportedSchemaVersion,
                      !columns.contains("capture_id") {
                throw AssetStoreError(
                    operation: "validate schema",
                    sqliteCode: SQLITE_CORRUPT,
                    detail: "versioned assets table is missing capture_id"
                )
            }
            try execute(
                "CREATE INDEX IF NOT EXISTS idx_assets_capture_id ON assets(capture_id)",
                operation: "create capture index"
            )
            try execute(
                "CREATE INDEX IF NOT EXISTS idx_assets_type ON assets(type)",
                operation: "create asset type index"
            )
            try execute(
                "CREATE INDEX IF NOT EXISTS idx_assets_status ON assets(status)",
                operation: "create asset status index"
            )
            try execute(
                "CREATE INDEX IF NOT EXISTS idx_assets_source ON assets(source)",
                operation: "create asset source index"
            )
            if version < Self.supportedSchemaVersion {
                try execute(
                    "PRAGMA user_version = \(Self.supportedSchemaVersion)",
                    operation: "advance schema version"
                )
            }
            try execute("COMMIT", operation: "commit schema migration")
        } catch {
            try? execute("ROLLBACK", operation: "rollback schema migration")
            throw error
        }
    }

    private func validateExistingDeletionSchema() throws {
        let version = try readUserVersion()
        guard version == Self.supportedSchemaVersion else {
            throw AssetStoreError(
                operation: "validate deletion schema",
                sqliteCode: SQLITE_MISMATCH,
                detail: "deletion requires existing schema version \(Self.supportedSchemaVersion); found \(version)"
            )
        }
        let requiredColumns: Set<String> = [
            "id", "capture_id", "type", "path", "created_at", "source", "speaker",
            "status", "related_note", "related_asset_ids", "duration_seconds", "summary",
        ]
        guard requiredColumns.isSubset(of: try columnNames(in: "assets")) else {
            throw AssetStoreError(
                operation: "validate deletion schema",
                sqliteCode: SQLITE_CORRUPT,
                detail: "existing assets table is missing deletion-required columns"
            )
        }
    }

    private func readUserVersion() throws -> Int32 {
        let statement = try prepare("PRAGMA user_version", operation: "read schema version")
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            throw sqliteError(operation: "read schema version", code: result)
        }
        return sqlite3_column_int(statement, 0)
    }

    private func columnNames(in table: String) throws -> Set<String> {
        let statement = try prepare(
            "PRAGMA table_info(\(table))",
            operation: "inspect \(table) schema"
        )
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return names }
            guard result == SQLITE_ROW else {
                throw sqliteError(operation: "read \(table) schema", code: result)
            }
            names.insert(requiredText(statement, column: 1))
        }
    }

    private func captureRowCount(_ captureID: CaptureID) throws -> Int {
        let statement = try prepare(
            "SELECT COUNT(*) FROM assets WHERE capture_id = ?",
            operation: "prepare capture identity lookup"
        )
        defer { sqlite3_finalize(statement) }
        try bindText(captureID.description, to: statement, index: 1)
        let result = sqlite3_step(statement)
        guard result == SQLITE_ROW else {
            throw sqliteError(operation: "read capture identity count", code: result)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func insertAsset(
        captureID: CaptureID,
        type: String,
        path: String,
        createdAt: String,
        role: CaptureAudioRole?,
        status: String,
        relatedNote: String?,
        relatedAssetIDs: [Int64],
        duration: Double?
    ) throws -> Int64 {
        let statement = try prepare(
            """
            INSERT INTO assets
                (capture_id, type, path, created_at, source, speaker, status,
                 related_note, related_asset_ids, duration_seconds, summary)
            VALUES (?, ?, ?, ?, 'facetime', ?, ?, ?, ?, ?, NULL)
            """,
            operation: "prepare asset insert"
        )
        defer { sqlite3_finalize(statement) }
        let relatedJSON = String(
            data: try JSONEncoder().encode(relatedAssetIDs),
            encoding: .utf8
        )!
        try bindText(captureID.description, to: statement, index: 1)
        try bindText(type, to: statement, index: 2)
        try bindText(path, to: statement, index: 3)
        try bindText(createdAt, to: statement, index: 4)
        try bindOptionalText(role?.rawValue, to: statement, index: 5)
        try bindText(status, to: statement, index: 6)
        try bindOptionalText(relatedNote, to: statement, index: 7)
        try bindText(relatedJSON, to: statement, index: 8)
        try bindOptionalDouble(duration, to: statement, index: 9)

        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw sqliteError(operation: "insert \(type) asset", code: result)
        }
        let rowID = sqlite3_last_insert_rowid(db)
        guard rowID > 0 else {
            throw AssetStoreError(
                operation: "read inserted row ID",
                sqliteCode: SQLITE_INTERNAL,
                detail: "SQLite returned a non-positive row ID"
            )
        }
        return rowID
    }

    private func updateRelatedAssetIDs(_ ids: [Int64], assetID: Int64) throws {
        let statement = try prepare(
            "UPDATE assets SET related_asset_ids = ? WHERE id = ?",
            operation: "prepare asset relationship update"
        )
        defer { sqlite3_finalize(statement) }
        let json = String(data: try JSONEncoder().encode(ids), encoding: .utf8)!
        try bindText(json, to: statement, index: 1)
        try bindInt64(assetID, to: statement, index: 2)
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE else {
            throw sqliteError(operation: "update asset relationships", code: result)
        }
        guard sqlite3_changes(db) == 1 else {
            throw AssetStoreError(
                operation: "update asset relationships",
                sqliteCode: SQLITE_NOTFOUND,
                detail: "asset row \(assetID) was not found"
            )
        }
    }

    private func queryRecords(
        whereClause: String?,
        bind: (OpaquePointer?) throws -> Void
    ) throws -> [StoredCaptureAsset] {
        var sql = "SELECT id, capture_id, type, path, created_at, source, speaker, status, "
            + "related_note, duration_seconds, summary, related_asset_ids FROM assets"
        if let whereClause { sql += " WHERE \(whereClause)" }
        sql += " ORDER BY id"
        let statement = try prepare(sql, operation: "prepare asset query")
        defer { sqlite3_finalize(statement) }
        try bind(statement)

        var rows: [StoredCaptureAsset] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else {
                throw sqliteError(operation: "step asset query", code: result)
            }
            rows.append(try decodeRecord(statement))
        }
    }

    private func decodeRecord(_ statement: OpaquePointer?) throws -> StoredCaptureAsset {
        let captureID: CaptureID?
        if let rawCaptureID = optionalText(statement, column: 1) {
            guard let uuid = UUID(uuidString: rawCaptureID) else {
                throw AssetStoreError(
                    operation: "decode capture ID",
                    sqliteCode: SQLITE_CORRUPT,
                    detail: "row contains invalid non-NULL capture_id \(rawCaptureID)"
                )
            }
            let decoded = CaptureID(rawValue: uuid)
            guard rawCaptureID == decoded.description else {
                throw AssetStoreError(
                    operation: "decode capture ID",
                    sqliteCode: SQLITE_CORRUPT,
                    detail: "row contains a non-canonical capture_id"
                )
            }
            captureID = decoded
            try validateStrictColumnTypes(statement)
        } else {
            captureID = nil
        }

        let role: CaptureAudioRole?
        if let rawRole = optionalText(statement, column: 6) {
            guard let decodedRole = CaptureAudioRole(rawValue: rawRole) else {
                if captureID == nil {
                    role = nil
                    return try decodeRecordRemainder(statement, captureID: captureID, role: role)
                }
                throw AssetStoreError(
                    operation: "decode audio role",
                    sqliteCode: SQLITE_CORRUPT,
                    detail: "row contains invalid audio role \(rawRole)"
                )
            }
            role = decodedRole
        } else {
            role = nil
        }
        return try decodeRecordRemainder(statement, captureID: captureID, role: role)
    }

    private func validateStrictColumnTypes(_ statement: OpaquePointer?) throws {
        let requiredTextColumns: [Int32] = [1, 2, 3, 4, 5, 7, 11]
        guard sqlite3_column_type(statement, 0) == SQLITE_INTEGER,
              requiredTextColumns.allSatisfy({ sqlite3_column_type(statement, $0) == SQLITE_TEXT }),
              ([6, 8, 10] as [Int32]).allSatisfy({ column in
                  let type = sqlite3_column_type(statement, column)
                  return type == SQLITE_NULL || type == SQLITE_TEXT
              }),
              {
                  let type = sqlite3_column_type(statement, 9)
                  return type == SQLITE_NULL || type == SQLITE_FLOAT || type == SQLITE_INTEGER
              }()
        else {
            throw AssetStoreError(
                operation: "decode capture row",
                sqliteCode: SQLITE_CORRUPT,
                detail: "UUID-bound row contains unsupported SQLite column types"
            )
        }
    }

    private func decodeRecordRemainder(
        _ statement: OpaquePointer?,
        captureID: CaptureID?,
        role: CaptureAudioRole?
    ) throws -> StoredCaptureAsset {
        let relatedJSON = requiredText(statement, column: 11)
        let relatedAssetIDs: [Int64]
        do {
            relatedAssetIDs = try JSONDecoder().decode(
                [Int64].self,
                from: Data(relatedJSON.utf8)
            )
        } catch {
            throw AssetStoreError(
                operation: "decode asset relationships",
                sqliteCode: SQLITE_CORRUPT,
                detail: "row contains invalid related_asset_ids JSON"
            )
        }
        let duration = sqlite3_column_type(statement, 9) == SQLITE_NULL
            ? nil
            : sqlite3_column_double(statement, 9)
        return StoredCaptureAsset(
            id: sqlite3_column_int64(statement, 0),
            captureID: captureID,
            type: requiredText(statement, column: 2),
            path: requiredText(statement, column: 3),
            createdAt: requiredText(statement, column: 4),
            source: requiredText(statement, column: 5),
            role: role,
            status: requiredText(statement, column: 7),
            relatedNote: optionalText(statement, column: 8),
            duration: duration,
            summary: optionalText(statement, column: 10),
            relatedAssetIDs: relatedAssetIDs
        )
    }

    private func validateOpenedDatabaseAuthorization() throws {
        _ = try Self.validateDatabaseAuthorization(
            databaseURL: databaseURL,
            authorization: authorization,
            requireDatabaseFile: true
        )
        guard let expected = openedDatabaseIdentity,
              try Self.regularFileIdentity(at: databaseURL) == expected
        else {
            throw Self.authorizationError("database file identity changed after open")
        }
    }

    private static func regularFileIdentity(at url: URL) throws -> CaptureFileIdentity {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            throw authorizationError(
                "database leaf lstat failed: \(String(cString: strerror(errno)))"
            )
        }
        let identity = CaptureFileIdentity(
            device: UInt64(information.st_dev),
            inode: UInt64(information.st_ino),
            kind: information.st_mode & S_IFMT == S_IFREG ? .regularFile : .other
        )
        guard identity.kind == .regularFile else {
            throw authorizationError("database leaf is not a regular non-symlink file")
        }
        return identity
    }

    private static func validateDatabaseAuthorization(
        databaseURL: URL,
        authorization: CaptureDatabaseAuthorization,
        requireDatabaseFile: Bool
    ) throws -> String {
        guard databaseURL.standardizedFileURL
                == authorization.databaseURL.standardizedFileURL
        else {
            throw authorizationError("database URL differs from its storage authorization")
        }
        let filename = databaseURL.lastPathComponent
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/")
        else {
            throw authorizationError(
                "database filename must be one non-traversing path component"
            )
        }
        guard databaseURL.deletingLastPathComponent().standardizedFileURL
                == authorization.parent.url.standardizedFileURL
        else {
            throw authorizationError("database parent differs from its pinned directory")
        }

        let canonicalRoot = try validatePinnedDirectory(authorization.hubRoot)
        let canonicalParent = try validatePinnedDirectory(authorization.parent)
        guard isInside(canonicalParent, root: canonicalRoot) else {
            throw authorizationError("resolved database parent escapes the pinned hub root")
        }
        let canonicalDatabasePath = canonicalParent + "/" + filename

        var information = stat()
        if lstat(databaseURL.path, &information) == 0 {
            guard information.st_mode & S_IFMT == S_IFREG else {
                throw authorizationError("database leaf is not a regular non-symlink file")
            }
            guard let resolved = realpath(databaseURL.path, nil) else {
                throw authorizationError(
                    "database leaf realpath failed: \(String(cString: strerror(errno)))"
                )
            }
            let resolvedPath = String(cString: resolved)
            free(resolved)
            guard resolvedPath == canonicalDatabasePath else {
                throw authorizationError("database leaf resolves outside its pinned parent")
            }
        } else if errno == ENOENT {
            guard !requireDatabaseFile else {
                throw authorizationError("database open did not create a regular file")
            }
        } else {
            throw authorizationError(
                "database leaf lstat failed: \(String(cString: strerror(errno)))"
            )
        }
        return canonicalDatabasePath
    }

    private static func validatePinnedDirectory(
        _ authorization: CaptureDirectoryAuthorization
    ) throws -> String {
        var information = stat()
        guard lstat(authorization.url.path, &information) == 0 else {
            throw authorizationError(
                "pinned directory lstat failed: \(String(cString: strerror(errno)))"
            )
        }
        let identity = CaptureFileIdentity(
            device: UInt64(information.st_dev),
            inode: UInt64(information.st_ino),
            kind: information.st_mode & S_IFMT == S_IFDIR ? .directory : .other
        )
        guard identity == authorization.identity,
              identity.kind == .directory
        else {
            throw authorizationError("pinned directory identity changed")
        }
        guard let resolved = realpath(authorization.url.path, nil) else {
            throw authorizationError(
                "pinned directory realpath failed: \(String(cString: strerror(errno)))"
            )
        }
        let canonicalPath = String(cString: resolved)
        free(resolved)
        guard canonicalPath == authorization.resolvedURL.path else {
            throw authorizationError("pinned directory resolved path changed")
        }
        return canonicalPath
    }

    private static func isInside(_ candidate: String, root: String) -> Bool {
        candidate == root || candidate.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private static func authorizationError(_ detail: String) -> AssetStoreError {
        AssetStoreError(
            operation: "validate database storage authorization",
            sqliteCode: SQLITE_CANTOPEN,
            detail: detail
        )
    }

    private func execute(_ sql: String, operation: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        defer { sqlite3_free(errorMessage) }
        guard result == SQLITE_OK else {
            let detail = errorMessage.map { String(cString: $0) }
                ?? db.map { String(cString: sqlite3_errmsg($0)) }
                ?? "unknown SQLite error"
            throw AssetStoreError(operation: operation, sqliteCode: result, detail: detail)
        }
    }

    private func prepare(_ sql: String, operation: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard result == SQLITE_OK else {
            throw sqliteError(operation: operation, code: result)
        }
        return statement
    }

    private func bindText(_ value: String, to statement: OpaquePointer?, index: Int32) throws {
        let result = sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        guard result == SQLITE_OK else {
            throw sqliteError(operation: "bind text parameter \(index)", code: result)
        }
    }

    private func bindOptionalText(
        _ value: String?,
        to statement: OpaquePointer?,
        index: Int32
    ) throws {
        if let value {
            try bindText(value, to: statement, index: index)
        } else {
            let result = sqlite3_bind_null(statement, index)
            guard result == SQLITE_OK else {
                throw sqliteError(operation: "bind NULL parameter \(index)", code: result)
            }
        }
    }

    private func bindOptionalDouble(
        _ value: Double?,
        to statement: OpaquePointer?,
        index: Int32
    ) throws {
        let result = value.map { sqlite3_bind_double(statement, index, $0) }
            ?? sqlite3_bind_null(statement, index)
        guard result == SQLITE_OK else {
            throw sqliteError(operation: "bind numeric parameter \(index)", code: result)
        }
    }

    private func bindInt64(_ value: Int64, to statement: OpaquePointer?, index: Int32) throws {
        let result = sqlite3_bind_int64(statement, index, value)
        guard result == SQLITE_OK else {
            throw sqliteError(operation: "bind integer parameter \(index)", code: result)
        }
    }

    private func requiredText(_ statement: OpaquePointer?, column: Int32) -> String {
        guard let raw = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: raw)
    }

    private func optionalText(_ statement: OpaquePointer?, column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let raw = sqlite3_column_text(statement, column)
        else { return nil }
        return String(cString: raw)
    }

    private func sqliteError(operation: String, code: Int32) -> AssetStoreError {
        let detail = db.map { String(cString: sqlite3_errmsg($0)) }
            ?? "database is not open"
        return AssetStoreError(operation: operation, sqliteCode: code, detail: detail)
    }

    deinit {
        if let db { sqlite3_close(db) }
    }
}
