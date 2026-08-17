from pathlib import Path
import shutil
import subprocess
import tempfile

import pytest


ROOT = Path(__file__).resolve().parents[1]
CORE_SOURCES = sorted((ROOT / "Sources" / "ZenithCaptureCore").glob("*.swift"))

HARNESS = r'''
import Darwin
import Foundation
import SQLite3
@testable import ZenithCaptureCore

enum Injected: Error { case failure }

let targetID = CaptureID(
    rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
)
let otherID = CaptureID(
    rawValue: UUID(uuidString: "20000000-0000-0000-0000-000000000002")!
)
let absentID = CaptureID(
    rawValue: UUID(uuidString: "30000000-0000-0000-0000-000000000003")!
)
let callDate = Date(timeIntervalSince1970: 1_700_000_000)
var cleanupRoots: [URL] = []

func require(
    _ condition: @autoclosure () throws -> Bool,
    _ message: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let passed: Bool
    do {
        passed = try condition()
    } catch {
        FileHandle.standardError.write(Data("FAIL \(file):\(line): \(message): \(error)\n".utf8))
        exit(1)
    }
    guard passed else {
        FileHandle.standardError.write(Data("FAIL \(file):\(line): \(message)\n".utf8))
        exit(1)
    }
}

func expectDeletionError(_ operation: () throws -> Void, _ message: String) -> CaptureDeletionError {
    do {
        try operation()
        require(false, message)
        return CaptureDeletionError(
            message: "unreachable",
            failedPaths: [],
            recoveryPaths: []
        )
    } catch let error as CaptureDeletionError {
        return error
    } catch {
        require(false, "\(message): wrong error \(error)")
        return CaptureDeletionError(
            message: "unreachable",
            failedPaths: [],
            recoveryPaths: []
        )
    }
}

func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

func sql(_ value: String) -> String {
    "'\(value.replacingOccurrences(of: "'", with: "''"))'"
}

func executeSQL(_ database: OpaquePointer?, _ statement: String) throws {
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

func executeSQL(at url: URL, _ statement: String) throws {
    var database: OpaquePointer?
    let result = sqlite3_open_v2(
        url.path,
        &database,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        nil
    )
    guard result == SQLITE_OK else {
        if database != nil { sqlite3_close(database) }
        throw NSError(domain: "SQLite", code: Int(result))
    }
    defer { sqlite3_close(database) }
    try executeSQL(database, statement)
}

func scalarInt(at url: URL, _ statement: String) throws -> Int {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        if database != nil { sqlite3_close(database) }
        throw NSError(domain: "SQLite", code: 1)
    }
    defer { sqlite3_close(database) }
    var query: OpaquePointer?
    guard sqlite3_prepare_v2(database, statement, -1, &query, nil) == SQLITE_OK else {
        throw NSError(domain: "SQLite", code: 2)
    }
    defer { sqlite3_finalize(query) }
    guard sqlite3_step(query) == SQLITE_ROW else { throw NSError(domain: "SQLite", code: 3) }
    return Int(sqlite3_column_int64(query, 0))
}

func makeLayout(_ name: String) throws -> CaptureStorageLayout {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ZenithDeletionHarness-\(name)-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    cleanupRoots.append(root)
    return CaptureStorageLayout(
        hubRoot: try LocalCaptureFileOperations().resolvedURL(at: root)
    )
}

@discardableResult
func persistCapture(
    _ layout: CaptureStorageLayout,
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

func makeStore(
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

func rowCount(_ layout: CaptureStorageLayout, _ id: CaptureID) throws -> Int {
    try scalarInt(
        at: layout.databaseURL,
        "SELECT COUNT(*) FROM assets WHERE capture_id = \(sql(id.description))"
    )
}

final class QuarantineRecycler: CaptureItemRecycling {
    let quarantine: URL
    let failBeforeMoveCall: Int?
    let failAfterMoveCall: Int?
    let replaceDestinationCall: Int?
    let swapSourceCall: Int?
    let afterMove: ((Int, URL) throws -> Void)?
    private(set) var calls = 0

    init(
        root: URL,
        failBeforeMoveCall: Int? = nil,
        failAfterMoveCall: Int? = nil,
        replaceDestinationCall: Int? = nil,
        swapSourceCall: Int? = nil,
        afterMove: ((Int, URL) throws -> Void)? = nil
    ) {
        quarantine = root.appendingPathComponent("quarantine", isDirectory: true)
        self.failBeforeMoveCall = failBeforeMoveCall
        self.failAfterMoveCall = failAfterMoveCall
        self.replaceDestinationCall = replaceDestinationCall
        self.swapSourceCall = swapSourceCall
        self.afterMove = afterMove
    }

    func recycleItem(at url: URL) throws -> URL? {
        calls += 1
        if calls == failBeforeMoveCall { throw Injected.failure }
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: true)
        if calls == swapSourceCall {
            let preserved = url.deletingLastPathComponent()
                .appendingPathComponent(".preserved-\(UUID())")
            try FileManager.default.moveItem(at: url, to: preserved)
            try Data("substituted-source".utf8).write(to: url)
        }
        let destination = quarantine.appendingPathComponent("\(calls)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: destination)
        try afterMove?(calls, destination)
        if calls == replaceDestinationCall {
            try FileManager.default.removeItem(at: destination)
            try Data("substituted-destination".utf8).write(to: destination)
        }
        if calls == failAfterMoveCall {
            throw CaptureItemRecycleError(
                message: "injected error after move",
                recycledURL: destination
            )
        }
        return destination
    }
}

final class MutateParentOnMissingLookupFiles: CaptureFileOperating {
    let base = LocalCaptureFileOperations()
    let missingURL: URL
    let directoryToReplace: URL
    var mutated = false

    init(missingURL: URL, directoryToReplace: URL) {
        self.missingURL = missingURL.standardizedFileURL
        self.directoryToReplace = directoryToReplace.standardizedFileURL
    }

    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func itemKind(at url: URL) throws -> CaptureFileKind { try base.itemKind(at: url) }
    func resolvedURL(at url: URL) throws -> URL { try base.resolvedURL(at: url) }
    func write(_ data: Data, to url: URL) throws { try base.write(data, to: url) }
    func moveItem(at source: URL, to destination: URL) throws {
        try base.moveItem(at: source, to: destination)
    }
    func removeItem(at url: URL) throws { try base.removeItem(at: url) }

    func fileIdentity(at url: URL) throws -> CaptureFileIdentity? {
        let identity = try base.fileIdentity(at: url)
        if !mutated, url.standardizedFileURL == missingURL, identity == nil {
            mutated = true
            let old = directoryToReplace.deletingLastPathComponent()
                .appendingPathComponent("replaced-parent-\(UUID())")
            try FileManager.default.moveItem(at: directoryToReplace, to: old)
            try FileManager.default.createDirectory(
                at: directoryToReplace,
                withIntermediateDirectories: false
            )
        }
        return identity
    }
}

func exactDisposition(_ paths: [String]) -> CaptureDeletionFileDisposition {
    let evidence = paths.enumerated().map {
        URL(fileURLWithPath: "/quarantine/evidence-\($0.offset)-\($0.element.hashValue)")
    }
    return CaptureDeletionFileDisposition(
        alreadyMissingURLs: evidence,
        completedStoredPaths: paths
    )
}

func exactDelete(
    _ store: AssetStore,
    paths: [String],
    storageChanged: Bool = false
) throws -> CaptureDeletionStoreOutcome {
    var evidence = exactDisposition(paths)
    if storageChanged {
        evidence = CaptureDeletionFileDisposition(
            movedItems: evidence.movedItems,
            alreadyMissingURLs: evidence.alreadyMissingURLs,
            failures: evidence.failures,
            completedStoredPaths: evidence.completedStoredPaths,
            storageAuthorizationChanged: true
        )
    }
    return try store.deleteCapture(
        targetID,
        validateStorage: {},
        disposeFiles: { _ in evidence }
    )
}

func createNonUniqueGraph(_ layout: CaptureStorageLayout) throws {
    try FileManager.default.createDirectory(
        at: layout.transcriptsDirectory,
        withIntermediateDirectories: true
    )
    try FileManager.default.createDirectory(
        at: layout.audioDirectory,
        withIntermediateDirectories: true
    )
    let transcript = layout.transcriptURLs(captureID: targetID, callDate: callDate).final
    let you = layout.audioDestination(captureID: targetID, callDate: callDate, role: .you).finalURL
    let remote = layout.audioDestination(captureID: targetID, callDate: callDate, role: .remote).finalURL
    for url in [transcript, you, remote] { try Data("asset".utf8).write(to: url) }
    let transcriptPath = try layout.relativePath(for: transcript)
    let youPath = try layout.relativePath(for: you)
    let remotePath = try layout.relativePath(for: remote)
    var database: OpaquePointer?
    guard sqlite3_open_v2(
        layout.databaseURL.path,
        &database,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
        nil
    ) == SQLITE_OK else { throw NSError(domain: "SQLite", code: 10) }
    defer { sqlite3_close(database) }
    try executeSQL(database, """
        CREATE TABLE assets (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            capture_id TEXT,
            type TEXT NOT NULL,
            path TEXT NOT NULL,
            created_at TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT '',
            speaker TEXT,
            status TEXT NOT NULL DEFAULT 'raw',
            related_note TEXT,
            related_asset_ids TEXT NOT NULL DEFAULT '[]',
            duration_seconds REAL,
            summary TEXT
        );
        PRAGMA user_version = 1;
        INSERT INTO assets VALUES
          (1, \(sql(targetID.description)), 'audio', \(sql(youPath)),
           '2023-11-14T22:13:20Z', 'facetime', 'you', 'transcribed',
           \(sql(transcriptPath)), '[3]', 1, NULL),
          (2, \(sql(targetID.description)), 'audio', \(sql(remotePath)),
           '2023-11-14T22:13:20Z', 'facetime', 'remote', 'transcribed',
           \(sql(transcriptPath)), '[3]', 2, NULL),
          (3, \(sql(targetID.description)), 'transcript', \(sql(transcriptPath)),
           '2023-11-14T22:13:20Z', 'facetime', NULL, 'unprocessed',
           \(sql(transcriptPath)), '[1,2]', NULL, NULL),
          (4, NULL, 'legacy', \(sql(youPath)), 'legacy', 'legacy', NULL, 'raw',
           NULL, '[]', NULL, NULL);
        """)
}

do {
    defer { for root in cleanupRoots { try? FileManager.default.removeItem(at: root) } }

    // Independent SQLite/filesystem oracle: same-minute UUID and NULL legacy data survive.
    do {
        let layout = try makeLayout("happy")
        let target = try persistCapture(layout, captureID: targetID)
        let other = try persistCapture(layout, captureID: otherID)
        try executeSQL(at: layout.databaseURL, """
            INSERT INTO assets
                (capture_id,type,path,created_at,source,speaker,status,
                 related_note,related_asset_ids,duration_seconds,summary)
            VALUES (NULL,'legacy','legacy/untouched','legacy','legacy',NULL,'raw',
                    NULL,'[]',NULL,NULL)
            """)
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        let result = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        require(result.removedRowCount == 3, "happy deletion removes exactly three rows")
        require(result.movedItems.count == 3, "happy deletion quarantines three files")
        require(target.artifactURLs.allSatisfy { !exists($0) }, "target files must be gone")
        require(other.artifactURLs.allSatisfy(exists), "same-minute other UUID files survive")
        require(try rowCount(layout, targetID) == 0, "target rows must be absent")
        require(try rowCount(layout, otherID) == 3, "same-minute rows must survive")
        require(
            try scalarInt(at: layout.databaseURL, "SELECT COUNT(*) FROM assets WHERE capture_id IS NULL") == 1,
            "legacy NULL row must survive"
        )
    }

    // Table-driven path validation reaches real SQLite and filesystem, with no recycler calls.
    for (index, unsafePath) in [
        "/tmp/absolute.wav",
        "assets/audio/../escape.wav",
        "assets/audio/./dot.wav",
        "assets\\audio\\backslash.wav",
        "capture/transcripts/sibling.wav",
        "assets/audio/nested/child.wav",
        "assets/audio/not-facetime-\(targetID)-you.wav",
        "assets/audio/control\u{1f}.wav",
    ].enumerated() {
        let layout = try makeLayout("unsafe-\(index)")
        _ = try persistCapture(layout, captureID: targetID)
        try executeSQL(
            at: layout.databaseURL,
            "UPDATE assets SET path = \(sql(unsafePath)) WHERE id = "
                + "(SELECT id FROM assets WHERE capture_id = \(sql(targetID.description)) "
                + "AND type = 'audio' ORDER BY id LIMIT 1)"
        )
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        _ = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        }, "unsafe path must fail: \(unsafePath)")
        require(recycler.calls == 0, "unsafe path must fail before recycler: \(unsafePath)")
        require(try rowCount(layout, targetID) == 3, "unsafe path must retain rows")
    }

    // Symlink/directory/FIFO leaf rejection.
    for kind in ["symlink", "directory", "fifo"] {
        let layout = try makeLayout("leaf-\(kind)")
        let bundle = try persistCapture(layout, captureID: targetID)
        let victim = bundle.audio[0].url
        try FileManager.default.removeItem(at: victim)
        if kind == "symlink" {
            let outside = layout.hubRoot.deletingLastPathComponent()
                .appendingPathComponent("outside-\(UUID()).wav")
            try Data("outside".utf8).write(to: outside)
            defer { try? FileManager.default.removeItem(at: outside) }
            try FileManager.default.createSymbolicLink(at: victim, withDestinationURL: outside)
        } else if kind == "directory" {
            try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: false)
        } else {
            require(mkfifo(victim.path, S_IRUSR | S_IWUSR) == 0, "FIFO fixture")
        }
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        _ = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        }, "unsafe \(kind) must fail")
        require(recycler.calls == 0, "unsafe \(kind) must not invoke recycler")
        require(try rowCount(layout, targetID) == 3, "unsafe \(kind) retains rows")
    }

    // All-missing is a successful idempotent disposal.
    do {
        let layout = try makeLayout("missing")
        let bundle = try persistCapture(layout, captureID: targetID)
        for url in bundle.artifactURLs { try FileManager.default.removeItem(at: url) }
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        let result = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        require(result.alreadyMissingURLs.count == 3, "three missing targets recorded")
        require(recycler.calls == 0, "missing files bypass recycler")
        require(try rowCount(layout, targetID) == 0, "missing-file retry commits rows")
    }

    // One missing target plus two present targets is complete evidence, not a partial failure.
    do {
        let layout = try makeLayout("one-missing")
        let bundle = try persistCapture(layout, captureID: targetID)
        try FileManager.default.removeItem(at: bundle.transcriptURL)
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        let result = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        require(result.alreadyMissingURLs.count == 1, "one missing target recorded")
        require(result.movedItems.count == 2, "two present targets quarantined")
        require(recycler.calls == 2, "recycler sees only present targets")
        require(try rowCount(layout, targetID) == 0, "mixed missing/moved evidence commits")
    }

    // Partial failure keeps the graph; retry recognizes two quarantined files as missing.
    do {
        let layout = try makeLayout("partial")
        _ = try persistCapture(layout, captureID: targetID)
        let firstRecycler = QuarantineRecycler(root: layout.hubRoot, failBeforeMoveCall: 2)
        let failure = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: firstRecycler).delete(captureID: targetID)
        }, "partial recycler failure")
        require(failure.movedItems.count == 2, "safe targets continue after one failure")
        require(try rowCount(layout, targetID) == 3, "partial failure retains graph")
        let retry = try CaptureDeletion(
            layout: layout,
            recycler: QuarantineRecycler(root: layout.hubRoot)
        ).delete(captureID: targetID)
        require(retry.alreadyMissingURLs.count == 2, "retry recognizes two disposed files")
        require(retry.movedItems.count == 1, "retry moves only remaining file")
        require(try rowCount(layout, targetID) == 0, "retry commits graph deletion")
    }

    // Typed error after a completed move preserves recovery evidence and remains retryable.
    do {
        let layout = try makeLayout("after-move")
        _ = try persistCapture(layout, captureID: targetID)
        let failure = expectDeletionError({
            _ = try CaptureDeletion(
                layout: layout,
                recycler: QuarantineRecycler(root: layout.hubRoot, failAfterMoveCall: 1)
            ).delete(captureID: targetID)
        }, "typed post-move failure")
        require(failure.movedItems.count == 3, "post-move failure reports all safely moved identities")
        require(failure.recoveryPaths.contains { $0.contains("quarantine") }, "recovery path reported")
        require(try rowCount(layout, targetID) == 3, "post-move failure retains graph")
    }

    // Source and destination inode substitution are independently rejected.
    for sourceSwap in [true, false] {
        let layout = try makeLayout(sourceSwap ? "source-swap" : "destination-swap")
        _ = try persistCapture(layout, captureID: targetID)
        let recycler = QuarantineRecycler(
            root: layout.hubRoot,
            replaceDestinationCall: sourceSwap ? nil : 1,
            swapSourceCall: sourceSwap ? 1 : nil
        )
        let failure = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        }, "inode substitution must fail")
        require(failure.message.contains("identity"), "inode substitution explains identity failure")
        require(try rowCount(layout, targetID) == 3, "inode substitution retains graph")
    }

    // Missing final target mutates a pinned parent after its lookup; full post-disposal validation catches it.
    do {
        let layout = try makeLayout("missing-parent-swap")
        let bundle = try persistCapture(layout, captureID: targetID)
        try FileManager.default.removeItem(at: bundle.transcriptURL)
        let files = MutateParentOnMissingLookupFiles(
            missingURL: bundle.transcriptURL,
            directoryToReplace: layout.audioDirectory
        )
        let failure = expectDeletionError({
            _ = try CaptureDeletion(
                layout: layout,
                fileOperations: files,
                recycler: QuarantineRecycler(root: layout.hubRoot)
            ).delete(captureID: targetID)
        }, "post-disposal parent mutation")
        require(files.mutated, "missing lookup performed parent mutation")
        require(failure.requiresReconciliation, "parent mutation requires reconciliation")
        require(try rowCount(layout, targetID) == 3, "parent mutation retains rows")
    }

    // Strict graph parsing: malformed JSON, asymmetric links, and an external inbound reference.
    for (index, mutation) in [
        "UPDATE assets SET related_asset_ids = '{bad' WHERE capture_id = ID AND type = 'transcript'",
        "UPDATE assets SET related_asset_ids = '[]' WHERE capture_id = ID AND type = 'transcript'",
        "INSERT INTO assets (capture_id,type,path,created_at,source,speaker,status,related_note,related_asset_ids,duration_seconds,summary) SELECT NULL,'note','legacy/inbound','legacy','legacy',NULL,'raw',path,'[]',NULL,NULL FROM assets WHERE capture_id = ID AND type = 'transcript'",
    ].enumerated() {
        let layout = try makeLayout("graph-\(index)")
        _ = try persistCapture(layout, captureID: targetID)
        try executeSQL(
            at: layout.databaseURL,
            mutation.replacingOccurrences(of: "ID", with: sql(targetID.description))
        )
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        _ = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        }, "malformed graph must fail")
        require(recycler.calls == 0, "malformed graph fails before recycler")
        require(try rowCount(layout, targetID) == 3, "malformed graph retains target")
    }

    // A legacy schema without a UNIQUE(path) constraint proves duplicate-path defense is explicit.
    do {
        let layout = try makeLayout("external-duplicate")
        try createNonUniqueGraph(layout)
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        _ = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: targetID)
        }, "external duplicate path")
        require(recycler.calls == 0, "external duplicate path fails before recycler")
        require(try rowCount(layout, targetID) == 3, "external duplicate retains target")
        require(
            try scalarInt(at: layout.databaseURL, "SELECT COUNT(*) FROM assets WHERE capture_id IS NULL") == 1,
            "external duplicate legacy row survives"
        )
    }

    // Missing UUID is not indexed and cannot authorize filesystem effects.
    do {
        let layout = try makeLayout("absent")
        _ = try persistCapture(layout, captureID: otherID)
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        let error = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler).delete(captureID: absentID)
        }, "absent UUID must be rejected as not indexed")
        require(error.kind == .notIndexed, "absent UUID is explicitly not indexed")
        require(error.removedRowCount == 0, "absent UUID removes zero rows")
        require(recycler.calls == 0, "absent UUID never reaches recycler")
        require(try rowCount(layout, otherID) == 3, "absent UUID preserves other graph")
    }

    // Deletion-only opens validate an existing schema without migrating it.
    do {
        let layout = try makeLayout("legacy-no-migration")
        _ = try CapturePersistence(layout: layout).prepareStorage()
        try executeSQL(at: layout.databaseURL, """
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
            INSERT INTO assets (type,path,created_at,source,status)
            VALUES ('audio','legacy.wav','legacy','legacy','raw');
            """)
        let recycler = QuarantineRecycler(root: layout.hubRoot)
        let error = expectDeletionError({
            _ = try CaptureDeletion(layout: layout, recycler: recycler)
                .delete(captureID: targetID)
        }, "legacy schema must not be migrated by deletion")
        require(error.removedRowCount == 0, "schema rejection removes zero rows")
        require(!error.requiresReconciliation, "schema rejection is pre-operation")
        require(recycler.calls == 0, "schema rejection never reaches recycler")
        require(try scalarInt(at: layout.databaseURL, "PRAGMA user_version") == 0,
                "deletion leaves legacy user_version unchanged")
        require(
            try scalarInt(
                at: layout.databaseURL,
                "SELECT COUNT(*) FROM pragma_table_info('assets') WHERE name = 'capture_id'"
            ) == 0,
            "deletion does not add capture_id"
        )
    }

    // Direct-store completion evidence must be complete, unique, and authorization-stable.
    for mode in ["incomplete", "duplicate", "storage-changed"] {
        let layout = try makeLayout("disposition-\(mode)")
        _ = try persistCapture(layout, captureID: targetID)
        let store = try makeStore(layout)
        let paths = try store.records(captureID: targetID).map(\.path)
        let outcome: CaptureDeletionStoreOutcome
        if mode == "storage-changed" {
            outcome = try exactDelete(store, paths: paths, storageChanged: true)
        } else {
            outcome = try store.deleteCapture(
                targetID,
                validateStorage: {},
                disposeFiles: { _ in
                    let chosen = mode == "incomplete"
                        ? Array(paths.dropLast())
                        : [paths[0], paths[0], paths[2]]
                    return CaptureDeletionFileDisposition(
                        alreadyMissingURLs: chosen.enumerated().map {
                            URL(fileURLWithPath: "/quarantine/\($0.offset)")
                        },
                        completedStoredPaths: chosen
                    )
                }
            )
        }
        switch outcome {
        case .committed, .committedAfterReportedError:
            require(false, "invalid \(mode) disposition must not commit")
        default:
            break
        }
        require(try store.records(captureID: targetID).count == 3, "invalid disposition retains rows")
    }

    // Commit ambiguity: before is absent/not-committed, after is committed, partial is indeterminate.
    do {
        let layout = try makeLayout("before-commit")
        _ = try persistCapture(layout, captureID: targetID)
        let store = try makeStore(
            layout,
            hooks: AssetStoreFaultHooks(beforeCommit: { throw Injected.failure })
        )
        let paths = try store.records(captureID: targetID).map(\.path)
        guard case .notCommitted = try exactDelete(store, paths: paths) else {
            require(false, "before-commit error must reconcile not committed")
            fatalError()
        }
        require(try store.records(captureID: targetID).count == 3, "before-commit retains rows")
    }
    do {
        let layout = try makeLayout("after-commit")
        _ = try persistCapture(layout, captureID: targetID)
        let store = try makeStore(
            layout,
            hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { _ in throw Injected.failure })
        )
        let paths = try store.records(captureID: targetID).map(\.path)
        guard case .committedAfterReportedError(let removed, _, _) = try exactDelete(store, paths: paths) else {
            require(false, "after-commit error must reconcile committed")
            fatalError()
        }
        require(removed == 3, "after-commit reports exact removed rows")
        require(try store.records(captureID: targetID).isEmpty, "after-commit rows absent")
    }
    do {
        let layout = try makeLayout("partial-commit")
        _ = try persistCapture(layout, captureID: targetID)
        let store = try makeStore(
            layout,
            hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { database in
                try executeSQL(database, """
                    INSERT INTO assets
                        (capture_id,type,path,created_at,source,speaker,status,
                         related_note,related_asset_ids,duration_seconds,summary)
                    VALUES (\(sql(targetID.description)),'audio','assets/audio/partial.wav',
                            '2023-11-14T22:13:20Z','facetime','you','transcribed',
                            'capture/transcripts/partial.md','[]',1,NULL)
                    """)
                throw Injected.failure
            })
        )
        let paths = try store.records(captureID: targetID).map(\.path)
        guard case .reconciliationRequired = try exactDelete(store, paths: paths) else {
            require(false, "partial after-commit state must require reconciliation")
            fatalError()
        }
    }

    // A real SQLite BEFORE DELETE failure rolls back rows; after dropping it, retry finishes.
    do {
        let layout = try makeLayout("blocking-trigger")
        _ = try persistCapture(layout, captureID: targetID)
        try executeSQL(
            at: layout.databaseURL,
            "CREATE TRIGGER block_delete BEFORE DELETE ON assets "
                + "BEGIN SELECT RAISE(ABORT, 'blocked'); END"
        )
        _ = expectDeletionError({
            _ = try CaptureDeletion(
                layout: layout,
                recycler: QuarantineRecycler(root: layout.hubRoot)
            ).delete(captureID: targetID)
        }, "blocking delete trigger")
        require(try rowCount(layout, targetID) == 3, "delete trigger rollback retains rows")
        try executeSQL(at: layout.databaseURL, "DROP TRIGGER block_delete")
        let retry = try CaptureDeletion(
            layout: layout,
            recycler: QuarantineRecycler(root: layout.hubRoot)
        ).delete(captureID: targetID)
        require(retry.alreadyMissingURLs.count == 3, "trigger retry sees quarantined files")
        require(try rowCount(layout, targetID) == 0, "trigger retry commits after drop")
    }

    // A successful DELETE statement is not enough: a trigger that reinserts a
    // target row must be detected before COMMIT and rolled back.
    do {
        let layout = try makeLayout("reinserting-trigger")
        _ = try persistCapture(layout, captureID: targetID)
        try executeSQL(at: layout.databaseURL, """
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
            END;
            """)
        _ = expectDeletionError({
            _ = try CaptureDeletion(
                layout: layout,
                recycler: QuarantineRecycler(root: layout.hubRoot)
            ).delete(captureID: targetID)
        }, "reinserting delete trigger")
        require(try rowCount(layout, targetID) == 3, "reinsertion is rolled back")
        try executeSQL(at: layout.databaseURL, "DROP TRIGGER reinsert_target")
        let retry = try CaptureDeletion(
            layout: layout,
            recycler: QuarantineRecycler(root: layout.hubRoot)
        ).delete(captureID: targetID)
        require(retry.alreadyMissingURLs.count == 3, "reinsertion retry sees moved files")
        require(try rowCount(layout, targetID) == 0, "reinsertion retry commits")
    }

    // A delete trigger cannot silently mutate unrelated data; the whole DB change rolls back.
    do {
        let layout = try makeLayout("trigger-collateral")
        _ = try persistCapture(layout, captureID: targetID)
        try executeSQL(at: layout.databaseURL, """
            INSERT INTO assets
                (capture_id,type,path,created_at,source,speaker,status,
                 related_note,related_asset_ids,duration_seconds,summary)
            VALUES (NULL,'legacy','legacy/sentinel','legacy','legacy',NULL,'raw',NULL,'[]',NULL,NULL);
            CREATE TRIGGER mutate_unrelated AFTER DELETE ON assets
            WHEN OLD.capture_id = \(sql(targetID.description))
            BEGIN
                UPDATE assets SET status = 'mutated' WHERE capture_id IS NULL;
            END;
            """)
        _ = expectDeletionError({
            _ = try CaptureDeletion(
                layout: layout,
                recycler: QuarantineRecycler(root: layout.hubRoot)
            ).delete(captureID: targetID)
        }, "collateral trigger mutation")
        require(try rowCount(layout, targetID) == 3, "collateral trigger rollback retains target")
        require(
            try scalarInt(
                at: layout.databaseURL,
                "SELECT COUNT(*) FROM assets WHERE capture_id IS NULL AND status = 'raw'"
            ) == 1,
            "collateral trigger rollback restores unrelated row"
        )
    }

    print("capture deletion harness passed")
} catch {
    FileHandle.standardError.write(Data("UNEXPECTED: \(error)\n".utf8))
    exit(1)
}
'''


def test_capture_deletion_executes_at_real_swift_sqlite_filesystem_boundaries():
    swiftc = shutil.which("swiftc")
    if swiftc is None:
        pytest.skip("swiftc is required for the capture deletion harness")

    with tempfile.TemporaryDirectory(prefix="zenith-capture-deletion-") as temp:
        temp_path = Path(temp)
        main = temp_path / "main.swift"
        library = temp_path / "libZenithCaptureCore.dylib"
        module = temp_path / "ZenithCaptureCore.swiftmodule"
        executable = temp_path / "capture-deletion-tests"
        main.write_text(HARNESS)

        module_result = subprocess.run(
            [
                swiftc,
                *map(str, CORE_SOURCES),
                "-emit-library",
                "-emit-module",
                "-enable-testing",
                "-module-name",
                "ZenithCaptureCore",
                "-emit-module-path",
                str(module),
                "-lsqlite3",
                "-o",
                str(library),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert module_result.returncode == 0, module_result.stderr

        compile_result = subprocess.run(
            [
                swiftc,
                str(main),
                "-I",
                str(temp_path),
                "-L",
                str(temp_path),
                "-lZenithCaptureCore",
                "-lsqlite3",
                "-Xlinker",
                "-rpath",
                "-Xlinker",
                str(temp_path),
                "-o",
                str(executable),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert compile_result.returncode == 0, compile_result.stderr

        run_result = subprocess.run(
            [str(executable)], capture_output=True, text=True, check=False
        )
        assert run_result.returncode == 0, run_result.stderr
        assert run_result.stdout.strip() == "capture deletion harness passed"
