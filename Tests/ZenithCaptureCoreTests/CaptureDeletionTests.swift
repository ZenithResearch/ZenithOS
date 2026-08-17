import Darwin
import Foundation
import SQLite3
import XCTest
@testable import ZenithCaptureCore

final class CaptureDeletionTests: XCTestCase {
    private let callDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let targetID = CaptureID(
        rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    )
    private let sameMinuteID = CaptureID(
        rawValue: UUID(uuidString: "20000000-0000-0000-0000-000000000002")!
    )

    func testDeletesOnlyAuthoritativeUUIDGraphAndPreservesSameMinuteAndLegacyRows() throws {
        let layout = try makeLayout("happy")
        let target = try persistCapture(layout: layout, captureID: targetID)
        let other = try persistCapture(layout: layout, captureID: sameMinuteID)
        try executeSQL(
            at: layout.databaseURL,
            """
            INSERT INTO assets
                (capture_id, type, path, created_at, source, speaker, status,
                 related_note, related_asset_ids, duration_seconds, summary)
            VALUES
                (NULL, 'audio', 'legacy/untouched.wav', 'legacy', 'legacy', NULL,
                 'raw', NULL, '[]', NULL, NULL)
            """
        )
        let recycler = QuarantineRecycler(root: layout.hubRoot)

        let result = try CaptureDeletion(
            layout: layout,
            recycler: recycler
        ).delete(captureID: targetID)

        XCTAssertEqual(result.removedRowCount, 3)
        XCTAssertEqual(result.movedItems.count, 3)
        XCTAssertTrue(target.artifactURLs.allSatisfy { !exists($0) })
        XCTAssertTrue(other.artifactURLs.allSatisfy(exists))
        let remaining = try makeStore(layout).records()
        XCTAssertEqual(remaining.filter { $0.captureID == sameMinuteID }.count, 3)
        XCTAssertEqual(remaining.filter { $0.captureID == nil }.map(\.path), ["legacy/untouched.wav"])
    }

    func testUnsafeStoredPathsAreRejectedBeforeRecyclerIsCalled() throws {
        let cases = [
            "/tmp/absolute.wav",
            "assets/audio/../escape.wav",
            "assets/audio/./dot.wav",
            "assets\\audio\\backslash.wav",
            "capture/transcripts/sibling.wav",
            "assets/audio/nested/child.wav",
            "assets/audio/not-facetime-\(targetID)-you.wav",
            "assets/audio/control\u{1f}.wav",
        ]

        for (index, path) in cases.enumerated() {
            let layout = try makeLayout("unsafe-\(index)")
            _ = try persistCapture(layout: layout, captureID: targetID)
            try updateFirstAudioPath(path, captureID: targetID, databaseURL: layout.databaseURL)
            let recycler = QuarantineRecycler(root: layout.hubRoot)

            let error = try XCTUnwrap(captureError {
                try CaptureDeletion(layout: layout, recycler: recycler)
                    .delete(captureID: self.targetID)
            } as? CaptureDeletionError)

            XCTAssertEqual(recycler.calls, 0, "unsafe path: \(path)")
            XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)
            XCTAssertFalse(error.failedPaths.isEmpty)
        }
    }

    func testUnsafeLastTargetPreventsEarlierValidTargetsFromMoving() throws {
        let layout = try makeLayout("unsafe-last")
        let bundle = try persistCapture(layout: layout, captureID: targetID)
        try executeSQL(
            at: layout.databaseURL,
            "UPDATE assets SET path = 'capture/transcripts/nested/unsafe.md', "
                + "related_note = 'capture/transcripts/nested/unsafe.md' "
                + "WHERE capture_id = \(sql(targetID.description)) AND type = 'transcript'"
        )
        try executeSQL(
            at: layout.databaseURL,
            "UPDATE assets SET related_note = 'capture/transcripts/nested/unsafe.md' "
                + "WHERE capture_id = \(sql(targetID.description)) AND type = 'audio'"
        )
        let recycler = QuarantineRecycler(root: layout.hubRoot)

        XCTAssertThrowsError(
            try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        )
        XCTAssertEqual(recycler.calls, 0)
        XCTAssertTrue(bundle.artifactURLs.allSatisfy(exists))
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)
    }

    func testSymlinkDirectoryAndFIFOAreRejectedWithoutRecyclingAnything() throws {
        for kind in UnsafeLeaf.allCases {
            let layout = try makeLayout("leaf-\(kind.rawValue)")
            let bundle = try persistCapture(layout: layout, captureID: targetID)
            let victim = bundle.audio[0].url
            try FileManager.default.removeItem(at: victim)
            switch kind {
            case .symlink:
                let outside = layout.hubRoot.deletingLastPathComponent()
                    .appendingPathComponent("outside-\(UUID()).wav")
                try Data("outside".utf8).write(to: outside)
                addTeardownBlock { try? FileManager.default.removeItem(at: outside) }
                try FileManager.default.createSymbolicLink(at: victim, withDestinationURL: outside)
            case .directory:
                try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
            case .fifo:
                XCTAssertEqual(mkfifo(victim.path, S_IRUSR | S_IWUSR), 0)
            }
            let recycler = QuarantineRecycler(root: layout.hubRoot)

            XCTAssertThrowsError(
                try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
            )
            XCTAssertEqual(recycler.calls, 0, "unsafe leaf: \(kind.rawValue)")
            XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)
        }
    }

    func testMissingFilesAreAlreadyDisposedAndRowsCommit() throws {
        let layout = try makeLayout("missing")
        let bundle = try persistCapture(layout: layout, captureID: targetID)
        for url in bundle.artifactURLs { try FileManager.default.removeItem(at: url) }
        let recycler = QuarantineRecycler(root: layout.hubRoot)

        let result = try CaptureDeletion(layout: layout, recycler: recycler)
            .delete(captureID: targetID)

        XCTAssertEqual(result.alreadyMissingURLs.count, 3)
        XCTAssertEqual(result.movedItems.count, 0)
        XCTAssertEqual(recycler.calls, 0)
        XCTAssertTrue(try makeStore(layout).records(captureID: targetID).isEmpty)
    }

    func testPartialRecycleFailureKeepsRowsAndRetryFinishesIdempotently() throws {
        let layout = try makeLayout("partial-retry")
        _ = try persistCapture(layout: layout, captureID: targetID)
        let firstRecycler = QuarantineRecycler(root: layout.hubRoot, failBeforeMoveCall: 2)

        let firstError = try XCTUnwrap(captureError {
            try CaptureDeletion(layout: layout, recycler: firstRecycler)
                .delete(captureID: self.targetID)
        } as? CaptureDeletionError)
        XCTAssertEqual(firstError.movedItems.count, 2)
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)

        let retryRecycler = QuarantineRecycler(root: layout.hubRoot)
        let result = try CaptureDeletion(layout: layout, recycler: retryRecycler)
            .delete(captureID: targetID)
        XCTAssertEqual(result.alreadyMissingURLs.count, 2)
        XCTAssertEqual(result.movedItems.count, 1)
        XCTAssertTrue(try makeStore(layout).records(captureID: targetID).isEmpty)
    }

    func testTypedErrorAfterMoveReportsRecoveryAndRetryCompletes() throws {
        let layout = try makeLayout("error-after-move")
        _ = try persistCapture(layout: layout, captureID: targetID)
        let firstRecycler = QuarantineRecycler(root: layout.hubRoot, failAfterMoveCall: 1)

        let error = try XCTUnwrap(captureError {
            try CaptureDeletion(layout: layout, recycler: firstRecycler)
                .delete(captureID: self.targetID)
        } as? CaptureDeletionError)
        XCTAssertEqual(error.movedItems.count, 3)
        XCTAssertEqual(error.recoveryPaths.filter { $0.contains("quarantine") }.count, 1)
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)

        let result = try CaptureDeletion(
            layout: layout,
            recycler: QuarantineRecycler(root: layout.hubRoot)
        ).delete(captureID: targetID)
        XCTAssertEqual(result.alreadyMissingURLs.count, 3)
        XCTAssertEqual(result.movedItems.count, 0)
        XCTAssertTrue(try makeStore(layout).records(captureID: targetID).isEmpty)
    }

    func testRecyclerDestinationMustRetainPreflightIdentity() throws {
        let layout = try makeLayout("identity-swap")
        _ = try persistCapture(layout: layout, captureID: targetID)
        let recycler = QuarantineRecycler(root: layout.hubRoot, replaceDestinationCall: 1)

        let error = try XCTUnwrap(captureError {
            try CaptureDeletion(layout: layout, recycler: recycler)
                .delete(captureID: self.targetID)
        } as? CaptureDeletionError)

        XCTAssertTrue(error.message.contains("identity"))
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)
    }

    func testParentMutationAfterMoveRequiresReconciliationAndKeepsRows() throws {
        let layout = try makeLayout("parent-mutation")
        _ = try persistCapture(layout: layout, captureID: targetID)
        let recycler = QuarantineRecycler(
            root: layout.hubRoot,
            afterMove: { call, _ in
                guard call == 1 else { return }
                let movedParent = layout.hubRoot.appendingPathComponent("audio-parent-old")
                try FileManager.default.moveItem(at: layout.audioDirectory, to: movedParent)
                try FileManager.default.createDirectory(
                    at: layout.audioDirectory,
                    withIntermediateDirectories: false
                )
            }
        )

        let error = try XCTUnwrap(captureError {
            try CaptureDeletion(layout: layout, recycler: recycler)
                .delete(captureID: self.targetID)
        } as? CaptureDeletionError)
        XCTAssertTrue(error.requiresReconciliation)
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)
    }

    func testDeleteTriggerFailureRetainsRowsAndRetryAfterDroppingTriggerCompletes() throws {
        let layout = try makeLayout("trigger")
        _ = try persistCapture(layout: layout, captureID: targetID)
        try executeSQL(
            at: layout.databaseURL,
            "CREATE TRIGGER block_delete BEFORE DELETE ON assets "
                + "BEGIN SELECT RAISE(ABORT, 'blocked'); END"
        )

        XCTAssertThrowsError(
            try CaptureDeletion(
                layout: layout,
                recycler: QuarantineRecycler(root: layout.hubRoot)
            ).delete(captureID: targetID)
        )
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)

        try executeSQL(at: layout.databaseURL, "DROP TRIGGER block_delete")
        let result = try CaptureDeletion(
            layout: layout,
            recycler: QuarantineRecycler(root: layout.hubRoot)
        ).delete(captureID: targetID)
        XCTAssertEqual(result.alreadyMissingURLs.count, 3)
        XCTAssertTrue(try makeStore(layout).records(captureID: targetID).isEmpty)
    }

    func testAfterDeleteTriggerCannotReinsertTargetRowsAndClaimSuccess() throws {
        let layout = try makeLayout("reinserting-trigger")
        _ = try persistCapture(layout: layout, captureID: targetID)
        try executeSQL(
            at: layout.databaseURL,
            """
            CREATE TRIGGER reinsert_target AFTER DELETE ON assets
            WHEN OLD.type = 'transcript'
            BEGIN
                INSERT INTO assets
                    (capture_id,type,path,created_at,source,speaker,status,
                     related_note,related_asset_ids,duration_seconds,summary)
                VALUES
                    (OLD.capture_id,OLD.type,OLD.path,OLD.created_at,OLD.source,
                     OLD.speaker,OLD.status,OLD.related_note,
                     OLD.related_asset_ids,OLD.duration_seconds,OLD.summary);
            END
            """
        )

        XCTAssertThrowsError(
            try CaptureDeletion(
                layout: layout,
                recycler: QuarantineRecycler(root: layout.hubRoot)
            ).delete(captureID: targetID)
        )
        XCTAssertEqual(try makeStore(layout).records(captureID: targetID).count, 3)
    }

    func testAbsentUUIDIsNotIndexedAndNeverCallsRecycler() throws {
        let layout = try makeLayout("absent")
        _ = try persistCapture(layout: layout, captureID: sameMinuteID)
        let recycler = QuarantineRecycler(root: layout.hubRoot)

        let error = try XCTUnwrap(captureError {
            try CaptureDeletion(layout: layout, recycler: recycler)
                .delete(captureID: self.targetID)
        } as? CaptureDeletionError)

        XCTAssertEqual(error.kind, .notIndexed)
        XCTAssertEqual(error.removedRowCount, 0)
        XCTAssertEqual(recycler.calls, 0)
        XCTAssertEqual(try makeStore(layout).records(captureID: sameMinuteID).count, 3)
    }

    func testStoreRejectsIncompleteAndDuplicateFileDisposition() throws {
        for duplicate in [false, true] {
            let layout = try makeLayout("disposition-\(duplicate)")
            _ = try persistCapture(layout: layout, captureID: targetID)
            let store = try makeStore(layout)
            let expected = try store.records(captureID: targetID).map(\.path)

            let outcome = try store.deleteCapture(
                targetID,
                validateStorage: {},
                disposeFiles: { _ in
                    CaptureDeletionFileDisposition(
                        completedStoredPaths: duplicate
                            ? [expected[0], expected[0], expected[2]]
                            : Array(expected.dropLast())
                    )
                }
            )

            guard case .notCommitted = outcome else {
                return XCTFail("inexact disposition must not commit")
            }
            XCTAssertEqual(try store.records(captureID: targetID).count, 3)
        }
    }

    func testStoreRejectsChangedStorageAuthorizationDespiteExactEvidence() throws {
        let layout = try makeLayout("authorization-disposition")
        _ = try persistCapture(layout: layout, captureID: targetID)
        let store = try makeStore(layout)
        let paths = try store.records(captureID: targetID).map(\.path)
        let evidence = paths.enumerated().map {
            URL(fileURLWithPath: "/quarantine/evidence-\($0.offset)-\($0.element.hashValue)")
        }

        let outcome = try store.deleteCapture(
            targetID,
            validateStorage: {},
            disposeFiles: { _ in
                CaptureDeletionFileDisposition(
                    alreadyMissingURLs: evidence,
                    completedStoredPaths: paths,
                    storageAuthorizationChanged: true
                )
            }
        )

        guard case .reconciliationRequired = outcome else {
            return XCTFail("changed storage authorization must require reconciliation")
        }
        XCTAssertEqual(try store.records(captureID: targetID).count, 3)
    }

    func testCommitFaultHooksClassifyBeforeAfterAndPartialOutcomes() throws {
        do {
            let layout = try makeLayout("before-commit")
            _ = try persistCapture(layout: layout, captureID: targetID)
            let store = try makeStore(
                layout,
                hooks: AssetStoreFaultHooks(beforeCommit: { throw Injected.failure })
            )
            let paths = try store.records(captureID: targetID).map(\.path)
            let outcome = try exactDispositionDelete(store, paths: paths)
            guard case .notCommitted = outcome else {
                return XCTFail("pre-commit failure must reconcile to not committed")
            }
            XCTAssertEqual(try store.records(captureID: targetID).count, 3)
        }

        do {
            let layout = try makeLayout("after-commit")
            _ = try persistCapture(layout: layout, captureID: targetID)
            let store = try makeStore(
                layout,
                hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { _ in throw Injected.failure })
            )
            let paths = try store.records(captureID: targetID).map(\.path)
            let outcome = try exactDispositionDelete(store, paths: paths)
            guard case .committedAfterReportedError(let removed, _, _) = outcome else {
                return XCTFail("post-commit error with absent rows must classify committed")
            }
            XCTAssertEqual(removed, 3)
        }

        do {
            let layout = try makeLayout("partial-after-commit")
            _ = try persistCapture(layout: layout, captureID: targetID)
            let partialPath = "assets/audio/partial-ambiguity.wav"
            let store = try makeStore(
                layout,
                hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { database in
                    try executeSQL(
                        database,
                        """
                        INSERT INTO assets
                            (capture_id, type, path, created_at, source, speaker, status,
                             related_note, related_asset_ids, duration_seconds, summary)
                        VALUES
                            (\(sql(self.targetID.description)), 'audio', \(sql(partialPath)),
                             '2023-11-14T22:13:20Z', 'facetime', 'you', 'transcribed',
                             'capture/transcripts/partial.md', '[]', 1, NULL)
                        """
                    )
                    throw Injected.failure
                })
            )
            let paths = try store.records(captureID: targetID).map(\.path)
            let outcome = try exactDispositionDelete(store, paths: paths)
            guard case .reconciliationRequired = outcome else {
                return XCTFail("partial post-commit state must require reconciliation")
            }
        }
    }

    func testMalformedRelationshipsAndExternalReferencesNeverReachRecycler() throws {
        let mutations = [
            "UPDATE assets SET related_asset_ids = '{bad' WHERE capture_id = ID AND type = 'transcript'",
            "UPDATE assets SET related_asset_ids = '[]' WHERE capture_id = ID AND type = 'transcript'",
            "INSERT INTO assets (capture_id,type,path,created_at,source,speaker,status,related_note,related_asset_ids,duration_seconds,summary) SELECT NULL,'note','legacy/inbound.md','legacy','legacy',NULL,'raw',path,'[]',NULL,NULL FROM assets WHERE capture_id = ID AND type = 'transcript'",
        ]

        for (index, mutation) in mutations.enumerated() {
            let layout = try makeLayout("graph-\(index)")
            _ = try persistCapture(layout: layout, captureID: targetID)
            try executeSQL(
                at: layout.databaseURL,
                mutation.replacingOccurrences(of: "ID", with: sql(targetID.description))
            )
            let recycler = QuarantineRecycler(root: layout.hubRoot)

            XCTAssertThrowsError(
                try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
            )
            XCTAssertEqual(recycler.calls, 0)
            XCTAssertEqual(try countRows(at: layout.databaseURL, captureID: targetID), 3)
        }
    }

    // MARK: - Fixtures

    private func makeLayout(_ name: String) throws -> CaptureStorageLayout {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZenithDeletionTests-\(name)-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let resolved = try LocalCaptureFileOperations().resolvedURL(at: root)
        return CaptureStorageLayout(hubRoot: resolved)
    }

    @discardableResult
    private func persistCapture(
        layout: CaptureStorageLayout,
        captureID: CaptureID
    ) throws -> CaptureArtifactBundle {
        let persistence = CapturePersistence(layout: layout)
        let authorization = try persistence.prepareStorage()
        let audio = try CaptureAudioRole.allCases.enumerated().map { index, role in
            let destination = layout.audioDestination(
                captureID: captureID,
                callDate: callDate,
                role: role
            )
            try Data("\(role.rawValue)-\(captureID)".utf8).write(to: destination.stagingURL)
            return CapturedAudioFile(
                destination: destination,
                duration: Double(index + 1),
                ownership: try persistence.captureAudioOwnership(
                    at: destination.stagingURL,
                    storageAuthorization: authorization
                )
            )
        }
        return try persistence.persist(
            captureID: captureID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        )
    }

    private func makeStore(
        _ layout: CaptureStorageLayout,
        hooks: AssetStoreFaultHooks = .none
    ) throws -> AssetStore {
        let authorization = try CapturePersistence(layout: layout).prepareStorage()
        return try AssetStore(
            databaseURL: layout.databaseURL,
            authorization: authorization.databaseAuthorization,
            faultHooks: hooks,
            requireExistingDatabase: true,
            migrateIfNeeded: false
        )
    }

    private func exactDispositionDelete(
        _ store: AssetStore,
        paths: [String]
    ) throws -> CaptureDeletionStoreOutcome {
        let evidence = paths.enumerated().map {
            URL(fileURLWithPath: "/quarantine/evidence-\($0.offset)-\($0.element.hashValue)")
        }
        try store.deleteCapture(
            targetID,
            validateStorage: {},
            disposeFiles: { _ in
                CaptureDeletionFileDisposition(
                    alreadyMissingURLs: evidence,
                    completedStoredPaths: paths
                )
            }
        )
    }

    private func updateFirstAudioPath(
        _ path: String,
        captureID: CaptureID,
        databaseURL: URL
    ) throws {
        try executeSQL(
            at: databaseURL,
            "UPDATE assets SET path = \(sql(path)) WHERE id = "
                + "(SELECT id FROM assets WHERE capture_id = \(sql(captureID.description)) "
                + "AND type = 'audio' ORDER BY id LIMIT 1)"
        )
    }
}

private enum Injected: Error { case failure }

private func captureError<T>(
    _ operation: () throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) -> Error {
    do {
        _ = try operation()
        XCTFail("Expected operation to throw", file: file, line: line)
        return Injected.failure
    } catch {
        return error
    }
}

private enum UnsafeLeaf: String, CaseIterable {
    case symlink
    case directory
    case fifo
}

private final class QuarantineRecycler: CaptureItemRecycling {
    private let quarantine: URL
    private let failBeforeMoveCall: Int?
    private let failAfterMoveCall: Int?
    private let replaceDestinationCall: Int?
    private let afterMove: ((Int, URL) throws -> Void)?
    private(set) var calls = 0

    init(
        root: URL,
        failBeforeMoveCall: Int? = nil,
        failAfterMoveCall: Int? = nil,
        replaceDestinationCall: Int? = nil,
        afterMove: ((Int, URL) throws -> Void)? = nil
    ) {
        quarantine = root.appendingPathComponent("quarantine", isDirectory: true)
        self.failBeforeMoveCall = failBeforeMoveCall
        self.failAfterMoveCall = failAfterMoveCall
        self.replaceDestinationCall = replaceDestinationCall
        self.afterMove = afterMove
    }

    func recycleItem(at url: URL) throws -> URL? {
        calls += 1
        if calls == failBeforeMoveCall { throw Injected.failure }
        try FileManager.default.createDirectory(
            at: quarantine,
            withIntermediateDirectories: true
        )
        let destination = quarantine.appendingPathComponent("\(calls)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: destination)
        try afterMove?(calls, destination)
        if calls == replaceDestinationCall {
            try FileManager.default.removeItem(at: destination)
            try Data("wrong-inode".utf8).write(to: destination)
        }
        if calls == failAfterMoveCall {
            throw CaptureItemRecycleError(
                message: "injected error after quarantine move",
                recycledURL: destination
            )
        }
        return destination
    }
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

private func sql(_ value: String) -> String {
    "'\(value.replacingOccurrences(of: "'", with: "''"))'"
}

private func executeSQL(at databaseURL: URL, _ statement: String) throws {
    var database: OpaquePointer?
    let open = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil)
    guard open == SQLITE_OK else {
        defer { if database != nil { sqlite3_close(database) } }
        throw NSError(domain: "SQLite", code: Int(open))
    }
    defer { sqlite3_close(database) }
    try executeSQL(database, statement)
}

private func executeSQL(_ database: OpaquePointer?, _ statement: String) throws {
    var message: UnsafeMutablePointer<CChar>?
    let result = sqlite3_exec(database, statement, nil, nil, &message)
    guard result == SQLITE_OK else {
        let detail = message.map { String(cString: $0) } ?? "SQLite error \(result)"
        sqlite3_free(message)
        throw NSError(
            domain: "SQLite",
            code: Int(result),
            userInfo: [NSLocalizedDescriptionKey: detail]
        )
    }
}

private func countRows(at databaseURL: URL, captureID: CaptureID) throws -> Int {
    var database: OpaquePointer?
    guard sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        defer { if database != nil { sqlite3_close(database) } }
        throw NSError(domain: "SQLite", code: 1)
    }
    defer { sqlite3_close(database) }
    var query: OpaquePointer?
    guard sqlite3_prepare_v2(
        database,
        "SELECT COUNT(*) FROM assets WHERE capture_id = ?",
        -1,
        &query,
        nil
    ) == SQLITE_OK else {
        throw NSError(domain: "SQLite", code: 2)
    }
    defer { sqlite3_finalize(query) }
    sqlite3_bind_text(query, 1, captureID.description, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    guard sqlite3_step(query) == SQLITE_ROW else { throw NSError(domain: "SQLite", code: 3) }
    return Int(sqlite3_column_int(query, 0))
}
