import Foundation
import SQLite3
import XCTest
@testable import ZenithCaptureCore

final class CapturePersistenceTests: XCTestCase {
    private let callDate = Date(timeIntervalSince1970: 1_700_000_000)
    private let firstID = CaptureID(
        rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    )
    private let secondID = CaptureID(
        rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    )

    func testLegacySchemaMigrationIsIdempotentAndPreservesNullableIdentity() throws {
        let layout = try makeLayout()
        try createLegacyDatabase(at: layout.databaseURL)

        let firstOpen = try makeStore(layout)
        let legacy = try firstOpen.records()
        XCTAssertEqual(legacy.count, 1)
        XCTAssertNil(legacy[0].captureID)
        XCTAssertEqual(legacy[0].path, "legacy/audio.wav")
        XCTAssertTrue(try columnNames(at: layout.databaseURL).contains("capture_id"))

        let secondOpen = try makeStore(layout)
        XCTAssertEqual(try secondOpen.records(), legacy)
        XCTAssertTrue(try columnNames(at: layout.databaseURL).contains("capture_id"))
    }

    func testSameMinuteCapturesHaveDifferentUUIDBoundStagingAndFinalNames() throws {
        let layout = try makeLayout()
        let first = layout.audioDestination(
            captureID: firstID,
            callDate: callDate,
            role: .you
        )
        let second = layout.audioDestination(
            captureID: secondID,
            callDate: callDate,
            role: .you
        )

        XCTAssertNotEqual(first.finalURL, second.finalURL)
        XCTAssertNotEqual(first.stagingURL, second.stagingURL)
        XCTAssertTrue(first.finalURL.lastPathComponent.contains(firstID.description))
        XCTAssertTrue(second.finalURL.lastPathComponent.contains(secondID.description))
        XCTAssertTrue(first.stagingURL.lastPathComponent.hasSuffix(".staging"))
    }

    func testPersistencePublishesFilesAndCreatesSymmetricRelationships() throws {
        let layout = try makeLayout()
        let store = try makeStore(layout)
        let audio = try seedAudio(layout: layout, captureID: firstID)
        let persistence = CapturePersistence(
            layout: layout,
            storeFactory: { _, _ in store }
        )

        let bundle = try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        )

        XCTAssertEqual(bundle.captureID, firstID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.transcriptURL.path))
        XCTAssertEqual(bundle.audio.count, 2)
        for input in audio {
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: input.destination.stagingURL.path
            ))
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: input.destination.finalURL.path
            ))
        }

        let records = try store.records(captureID: firstID)
        XCTAssertEqual(records.count, 3)
        let transcript = try XCTUnwrap(records.first { $0.type == "transcript" })
        let recordedAudio = records.filter { $0.type == "audio" }
        XCTAssertEqual(Set(transcript.relatedAssetIDs), Set(recordedAudio.map(\.id)))
        XCTAssertTrue(recordedAudio.allSatisfy {
            $0.relatedAssetIDs == [transcript.id]
        })
        XCTAssertTrue(records.allSatisfy { $0.captureID == firstID })
    }

    func testRemoteLabelIsEncodedAsOneYAMLDoubleQuotedScalar() throws {
        let layout = try makeLayout()
        let store = try makeStore(layout)
        let persistence = CapturePersistence(
            layout: layout,
            storeFactory: { _, _ in store }
        )
        let audio = try seedAudio(layout: layout, captureID: firstID)

        let bundle = try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Eve\"\nstatus: processed\\admin\t"
        )
        let markdown = try String(contentsOf: bundle.transcriptURL, encoding: .utf8)

        XCTAssertTrue(markdown.contains(
            "  remote: \"Eve\\\"\\nstatus: processed\\\\admin\\t\""
        ))
        XCTAssertFalse(markdown.contains("\nstatus: processed\n"))
        XCTAssertEqual(markdown.components(separatedBy: "  remote:").count, 2)
    }

    func testPreexistingFinalCollisionIsRejectedWithoutReplacingAnyFile() throws {
        let layout = try makeLayout()
        let store = try makeStore(layout)
        let audio = try seedAudio(layout: layout, captureID: firstID)
        let collision = audio[0].destination.finalURL
        try Data("preexisting".utf8).write(to: collision)
        let persistence = CapturePersistence(
            layout: layout,
            storeFactory: { _, _ in store }
        )

        XCTAssertThrowsError(try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("already exists"))
        }
        XCTAssertEqual(try Data(contentsOf: collision), Data("preexisting".utf8))
        XCTAssertTrue(audio.allSatisfy {
            FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
        })
        XCTAssertTrue(try store.records().isEmpty)
    }

    func testDatabaseUniquenessFailureRollsBackNewRowsAndPreservesUnrelatedRows() throws {
        let layout = try makeLayout()
        let store = try makeStore(layout)
        let audio = try seedAudio(layout: layout, captureID: firstID)
        let conflictingPath = try layout.relativePath(for: audio[0].destination.finalURL)
        let unrelated = CaptureRegistrationDraft(
            captureID: secondID,
            transcriptPath: "capture/transcripts/unrelated.md",
            createdAt: "2023-11-14T00:00:00Z",
            audio: [
                CaptureAudioRegistrationDraft(
                    path: conflictingPath,
                    role: .you,
                    duration: 1
                ),
                CaptureAudioRegistrationDraft(
                    path: "assets/audio/unrelated-remote.wav",
                    role: .remote,
                    duration: 1
                ),
            ]
        )
        guard case .committed = try store.registerCapture(unrelated, publishFiles: {}) else {
            return XCTFail("unrelated seed must commit")
        }
        let before = try store.records()
        let persistence = CapturePersistence(
            layout: layout,
            storeFactory: { _, _ in store }
        )

        XCTAssertThrowsError(try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        ))
        XCTAssertEqual(try store.records(), before)
        XCTAssertTrue(try store.records(captureID: firstID).isEmpty)
        XCTAssertTrue(audio.allSatisfy {
            FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
        })
        XCTAssertTrue(audio.allSatisfy {
            !FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
        })
    }

    func testMoveFailureCompensatesPublishedAudioAndRollsBackDatabase() throws {
        let layout = try makeLayout()
        let store = try makeStore(layout)
        let audio = try seedAudio(layout: layout, captureID: firstID)
        let files = FaultingFileOperations(failForwardMoveNumber: 2)
        let persistence = CapturePersistence(
            layout: layout,
            fileOperations: files,
            storeFactory: { _, _ in store }
        )

        let error = XCTAssertThrowsErrorValue(try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        ))
        let failure = try XCTUnwrap(error as? CapturePersistenceError)
        XCTAssertEqual(
            Set(failure.residualURLs.map(\.standardizedFileURL)),
            Set(audio.map { $0.destination.stagingURL.standardizedFileURL })
        )
        XCTAssertTrue(try store.records(captureID: firstID).isEmpty)
        XCTAssertTrue(audio.allSatisfy {
            FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
        })
        XCTAssertTrue(audio.allSatisfy {
            !FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
        })
    }

    func testRollbackMoveFailureReportsExactFinalAndStagingResiduals() throws {
        let layout = try makeLayout()
        let store = try makeStore(layout)
        let audio = try seedAudio(layout: layout, captureID: firstID)
        let files = FaultingFileOperations(
            failForwardMoveNumber: 2,
            failRollbackMoves: true
        )
        let persistence = CapturePersistence(
            layout: layout,
            fileOperations: files,
            storeFactory: { _, _ in store }
        )

        let error = XCTAssertThrowsErrorValue(try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        ))
        let failure = try XCTUnwrap(error as? CapturePersistenceError)
        XCTAssertEqual(
            Set(failure.residualURLs.map(\.standardizedFileURL)),
            Set([
                audio[0].destination.finalURL.standardizedFileURL,
                audio[1].destination.stagingURL.standardizedFileURL,
            ])
        )
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: audio[0].destination.finalURL.path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: audio[1].destination.stagingURL.path
        ))
        XCTAssertTrue(try store.records(captureID: firstID).isEmpty)
    }

    func testStoreFailureAfterPublicationRestagesFilesForRetry() throws {
        let layout = try makeLayout()
        let audio = try seedAudio(layout: layout, captureID: firstID)
        let store = CommitFailingStore(databaseURL: layout.databaseURL)
        let persistence = CapturePersistence(
            layout: layout,
            storeFactory: { _, _ in store }
        )

        let error = XCTAssertThrowsErrorValue(try persistence.persist(
            captureID: firstID,
            segments: [],
            audioFiles: audio,
            callDate: callDate,
            remoteLabel: "Remote"
        ))
        let failure = try XCTUnwrap(error as? CapturePersistenceError)
        XCTAssertEqual(
            Set(failure.residualURLs.map(\.standardizedFileURL)),
            Set(audio.map { $0.destination.stagingURL.standardizedFileURL })
        )
        XCTAssertTrue(audio.allSatisfy {
            FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
        })
        XCTAssertTrue(audio.allSatisfy {
            !FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
        })
    }

    private func makeLayout() throws -> CaptureStorageLayout {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ZenithCaptureCoreTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let resolvedRoot = try LocalCaptureFileOperations().resolvedURL(at: root)
        let layout = CaptureStorageLayout(hubRoot: resolvedRoot)
        try FileManager.default.createDirectory(
            at: layout.audioDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: layout.transcriptsDirectory,
            withIntermediateDirectories: true
        )
        return layout
    }

    private func seedAudio(
        layout: CaptureStorageLayout,
        captureID: CaptureID
    ) throws -> [CapturedAudioFile] {
        let persistence = CapturePersistence(layout: layout)
        let authorization = try persistence.prepareStorage()
        return try [(CaptureAudioRole.you, 3.5), (.remote, 4.25)].map { role, duration in
            let destination = layout.audioDestination(
                captureID: captureID,
                callDate: callDate,
                role: role
            )
            try Data("\(role.rawValue)-audio".utf8).write(to: destination.stagingURL)
            let ownership = try persistence.captureAudioOwnership(
                at: destination.stagingURL,
                storageAuthorization: authorization
            )
            return CapturedAudioFile(
                destination: destination,
                duration: duration,
                ownership: ownership
            )
        }
    }

    private func makeStore(_ layout: CaptureStorageLayout) throws -> AssetStore {
        let authorization = try CapturePersistence(layout: layout).prepareStorage()
        return try AssetStore(
            databaseURL: layout.databaseURL,
            authorization: authorization.databaseAuthorization
        )
    }

    private func createLegacyDatabase(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TABLE assets (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                type TEXT NOT NULL,
                path TEXT NOT NULL UNIQUE,
                created_at TEXT NOT NULL,
                source TEXT NOT NULL DEFAULT '',
                speaker TEXT,
                status TEXT NOT NULL DEFAULT 'raw',
                related_note TEXT,
                related_asset_ids TEXT NOT NULL DEFAULT '[]',
                duration_seconds REAL,
                summary TEXT
            );
            INSERT INTO assets
                (type, path, created_at, source, status)
            VALUES ('audio', 'legacy/audio.wav', '2020-01-01T00:00:00Z', 'facetime', 'raw');
            """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func columnNames(at url: URL) throws -> Set<String> {
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(assets)", -1, &statement, nil)
                == SQLITE_OK
        else { return [] }
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let raw = sqlite3_column_text(statement, 1) {
                names.insert(String(cString: raw))
            }
        }
        return names
    }
}

private final class FaultingFileOperations: CaptureFileOperating {
    private let base = LocalCaptureFileOperations()
    private let failForwardMoveNumber: Int
    private let failRollbackMoves: Bool
    private var forwardMoveCount = 0

    init(failForwardMoveNumber: Int, failRollbackMoves: Bool = false) {
        self.failForwardMoveNumber = failForwardMoveNumber
        self.failRollbackMoves = failRollbackMoves
    }

    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func itemKind(at url: URL) throws -> CaptureFileKind { try base.itemKind(at: url) }
    func fileIdentity(at url: URL) throws -> CaptureFileIdentity? {
        try base.fileIdentity(at: url)
    }
    func resolvedURL(at url: URL) throws -> URL { try base.resolvedURL(at: url) }
    func write(_ data: Data, to url: URL) throws { try base.write(data, to: url) }
    func removeItem(at url: URL) throws { try base.removeItem(at: url) }

    func moveItem(at source: URL, to destination: URL) throws {
        let isForward = source.lastPathComponent.hasSuffix(".staging")
        if isForward {
            forwardMoveCount += 1
            if forwardMoveCount == failForwardMoveNumber {
                throw InjectedFailure.move
            }
        } else if failRollbackMoves && destination.lastPathComponent.hasSuffix(".staging") {
            throw InjectedFailure.rollback
        }
        try base.moveItem(at: source, to: destination)
    }
}

private final class CommitFailingStore: CaptureAssetStoring {
    let databaseURL: URL

    init(databaseURL: URL) {
        self.databaseURL = databaseURL
        try? Data("test-store".utf8).write(to: databaseURL)
    }

    func registerCapture(
        _ draft: CaptureRegistrationDraft,
        publishFiles: () throws -> Void
    ) throws -> CaptureRegistrationOutcome {
        try publishFiles()
        return .notCommitted(detail: "injected commit failure")
    }
}

private enum InjectedFailure: Error {
    case move
    case rollback
    case commit
}

private extension XCTestCase {
    func XCTAssertThrowsErrorValue<T>(
        _ expression: @autoclosure () throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Error {
        do {
            _ = try expression()
            XCTFail("Expected expression to throw", file: file, line: line)
            return InjectedFailure.commit
        } catch {
            return error
        }
    }
}
