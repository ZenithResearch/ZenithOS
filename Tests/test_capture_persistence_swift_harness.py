from pathlib import Path
import shutil
import subprocess
import tempfile

import pytest


ROOT = Path(__file__).resolve().parents[1]
CORE_SOURCES = sorted((ROOT / "Sources" / "ZenithCaptureCore").glob("*.swift"))

HARNESS = r'''
import Foundation
import SQLite3
@testable import ZenithCaptureCore

enum Injected: Error { case failure }

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

func expectFailure(_ operation: () throws -> Void, _ message: String) -> CapturePersistenceError {
    do {
        try operation()
        require(false, message)
        return CapturePersistenceError(message: "unreachable", residualURLs: [])
    } catch let error as CapturePersistenceError {
        return error
    } catch {
        require(false, "\(message): wrong error \(error)")
        return CapturePersistenceError(message: "unreachable", residualURLs: [])
    }
}

func makeLayout(_ name: String) throws -> CaptureStorageLayout {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ZenithCaptureHarness-\(name)-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let resolvedRoot = try LocalCaptureFileOperations().resolvedURL(at: root)
    return CaptureStorageLayout(hubRoot: resolvedRoot)
}

func seedAudio(
    _ layout: CaptureStorageLayout,
    captureID: CaptureID,
    callDate: Date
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

class DelegatingFiles: CaptureFileOperating {
    let base = LocalCaptureFileOperations()
    func createDirectory(at url: URL) throws { try base.createDirectory(at: url) }
    func itemKind(at url: URL) throws -> CaptureFileKind { try base.itemKind(at: url) }
    func fileIdentity(at url: URL) throws -> CaptureFileIdentity? { try base.fileIdentity(at: url) }
    func resolvedURL(at url: URL) throws -> URL { try base.resolvedURL(at: url) }
    func write(_ data: Data, to url: URL) throws { try base.write(data, to: url) }
    func moveItem(at source: URL, to destination: URL) throws {
        try base.moveItem(at: source, to: destination)
    }
    func removeItem(at url: URL) throws { try base.removeItem(at: url) }
}

final class NoTouchFiles: CaptureFileOperating {
    var calls = 0
    func touched() { calls += 1 }
    func createDirectory(at url: URL) throws { touched() }
    func itemKind(at url: URL) throws -> CaptureFileKind { touched(); return .missing }
    func fileIdentity(at url: URL) throws -> CaptureFileIdentity? { touched(); return nil }
    func resolvedURL(at url: URL) throws -> URL { touched(); return url }
    func write(_ data: Data, to url: URL) throws { touched() }
    func moveItem(at source: URL, to destination: URL) throws { touched() }
    func removeItem(at url: URL) throws { touched() }
}

final class WriteThenThrowFiles: DelegatingFiles {
    override func write(_ data: Data, to url: URL) throws {
        try base.write(data, to: url)
        throw Injected.failure
    }
}

final class FailSecondMoveFiles: DelegatingFiles {
    var forwardMoves = 0
    override func moveItem(at source: URL, to destination: URL) throws {
        if source.lastPathComponent.hasSuffix(".staging") {
            forwardMoves += 1
            if forwardMoves == 2 { throw Injected.failure }
        }
        try base.moveItem(at: source, to: destination)
    }
}

final class FailSecondMoveAndCompensationFiles: DelegatingFiles {
    var forwardMoves = 0
    override func moveItem(at source: URL, to destination: URL) throws {
        if source.lastPathComponent.hasSuffix(".staging") {
            forwardMoves += 1
            if forwardMoves == 2 { throw Injected.failure }
        } else if destination.lastPathComponent.hasSuffix(".staging") {
            throw Injected.failure
        }
        try base.moveItem(at: source, to: destination)
    }
}

final class ReplacePublishedFinalThenFailFiles: DelegatingFiles {
    let firstFinal: URL
    let replacementData = Data("replacement before compensation".utf8)
    var forwardMoves = 0

    init(firstFinal: URL) { self.firstFinal = firstFinal }

    override func moveItem(at source: URL, to destination: URL) throws {
        if source.lastPathComponent.hasSuffix(".staging") {
            forwardMoves += 1
            if forwardMoves == 2 {
                let replacementSource = firstFinal.deletingLastPathComponent()
                    .appendingPathComponent(".compensation-replacement-\(UUID())")
                try base.write(replacementData, to: replacementSource)
                try base.removeItem(at: firstFinal)
                try base.moveItem(at: replacementSource, to: firstFinal)
                throw Injected.failure
            }
        }
        try base.moveItem(at: source, to: destination)
    }
}

final class SwapAfterValidationFiles: DelegatingFiles {
    let target: URL
    var identityReads = 0
    init(target: URL) { self.target = target }

    override func fileIdentity(at url: URL) throws -> CaptureFileIdentity? {
        if url.standardizedFileURL == target.standardizedFileURL {
            identityReads += 1
            if identityReads == 2 {
                try base.removeItem(at: url)
                try base.write(Data("swapped".utf8), to: url)
            }
        }
        return try base.fileIdentity(at: url)
    }
}

final class SwapInsideMoveFiles: DelegatingFiles {
    let target: URL
    let replacementData = Data("late replacement".utf8)
    var didSwap = false

    init(target: URL) { self.target = target }

    override func moveItem(at source: URL, to destination: URL) throws {
        if !didSwap, source.standardizedFileURL == target.standardizedFileURL {
            didSwap = true
            let replacementSource = target.deletingLastPathComponent()
                .appendingPathComponent(".late-replacement-\(UUID())")
            try base.write(replacementData, to: replacementSource)
            try base.removeItem(at: target)
            try base.moveItem(at: replacementSource, to: target)
        }
        try base.moveItem(at: source, to: destination)
    }
}

final class SwapParentInsideMoveFiles: DelegatingFiles {
    let pinnedParent: URL
    let escapedParent: URL
    var didSwap = false

    init(pinnedParent: URL, escapedParent: URL) {
        self.pinnedParent = pinnedParent
        self.escapedParent = escapedParent
    }

    override func moveItem(at source: URL, to destination: URL) throws {
        if !didSwap, source.lastPathComponent.hasSuffix(".staging") {
            didSwap = true
            try FileManager.default.moveItem(at: pinnedParent, to: escapedParent)
            try FileManager.default.createSymbolicLink(
                at: pinnedParent,
                withDestinationURL: escapedParent
            )
        }
        try base.moveItem(at: source, to: destination)
    }
}

final class MoveThenThrowFiles: DelegatingFiles {
    var didThrow = false
    override func moveItem(at source: URL, to destination: URL) throws {
        try base.moveItem(at: source, to: destination)
        if !didThrow {
            didThrow = true
            throw Injected.failure
        }
    }
}

final class RemoveThenThrowFiles: DelegatingFiles {
    override func removeItem(at url: URL) throws {
        try base.removeItem(at: url)
        throw Injected.failure
    }
}

final class FailRemoveFiles: DelegatingFiles {
    override func removeItem(at url: URL) throws {
        throw Injected.failure
    }
}

func execSQL(_ db: OpaquePointer?, _ sql: String) {
    require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "SQL executes: \(sql)")
}

func makeStore(
    _ layout: CaptureStorageLayout,
    hooks: AssetStoreFaultHooks = .none
) throws -> AssetStore {
    let authorization = try CapturePersistence(layout: layout).prepareStorage()
    return try AssetStore(
        databaseURL: layout.databaseURL,
        authorization: authorization.databaseAuthorization,
        faultHooks: hooks
    )
}

let firstID = CaptureID(
    rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
)
let secondID = CaptureID(
    rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
)
let callDate = Date(timeIntervalSince1970: 1_700_000_000)

// The UUID, not minute precision, distinguishes every staging and final path.
let identityLayout = try makeLayout("same-minute")
defer { try? FileManager.default.removeItem(at: identityLayout.hubRoot) }
for role in CaptureAudioRole.allCases {
    let first = identityLayout.audioDestination(
        captureID: firstID, callDate: callDate, role: role
    )
    let second = identityLayout.audioDestination(
        captureID: secondID, callDate: callDate, role: role
    )
    require(first.stagingURL != second.stagingURL, "same-minute audio stages use UUIDs")
    require(first.finalURL != second.finalURL, "same-minute audio finals use UUIDs")
}
let firstTranscript = identityLayout.transcriptURLs(captureID: firstID, callDate: callDate)
let secondTranscript = identityLayout.transcriptURLs(captureID: secondID, callDate: callDate)
require(firstTranscript.staging != secondTranscript.staging, "same-minute transcript stages use UUIDs")
require(firstTranscript.final != secondTranscript.final, "same-minute transcript finals use UUIDs")

// Invalid roles/numbers fail before any filesystem operation or Int conversion.
let validationLayout = try makeLayout("validation")
defer { try? FileManager.default.removeItem(at: validationLayout.hubRoot) }
let duplicateRole = [
    CapturedAudioFile(
        destination: validationLayout.audioDestination(
            captureID: firstID, callDate: callDate, role: .you
        ),
        duration: 1
    ),
    CapturedAudioFile(
        destination: validationLayout.audioDestination(
            captureID: firstID, callDate: callDate, role: .you
        ),
        duration: 2
    ),
]
let roleFiles = NoTouchFiles()
let rolePersistence = CapturePersistence(layout: validationLayout, fileOperations: roleFiles)
_ = expectFailure({
    _ = try rolePersistence.persist(
        captureID: firstID, segments: [], audioFiles: duplicateRole,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "duplicate role must fail")
require(roleFiles.calls == 0, "invalid roles have no filesystem side effects")

let validDestinations = CaptureAudioRole.allCases.map {
    validationLayout.audioDestination(captureID: firstID, callDate: callDate, role: $0)
}
let validationParent = CaptureDirectoryAuthorization(
    url: validationLayout.audioDirectory,
    resolvedURL: validationLayout.audioDirectory,
    identity: CaptureFileIdentity(device: 1, inode: 1, kind: .directory)
)
let validationOwnerships = validDestinations.enumerated().map { index, destination in
    CaptureAudioOwnership(
        url: destination.stagingURL,
        identity: CaptureFileIdentity(
            device: 1,
            inode: UInt64(index + 10),
            kind: .regularFile
        ),
        parent: validationParent
    )
}
let invalidDurationFiles = NoTouchFiles()
let invalidDurationPersistence = CapturePersistence(
    layout: validationLayout, fileOperations: invalidDurationFiles
)
_ = expectFailure({
    _ = try invalidDurationPersistence.persist(
        captureID: firstID,
        segments: [],
        audioFiles: [
            CapturedAudioFile(destination: validDestinations[0], duration: -.infinity),
            CapturedAudioFile(destination: validDestinations[1], duration: 1),
        ],
        callDate: callDate,
        remoteLabel: "Remote"
    )
}, "non-finite duration must fail")
require(invalidDurationFiles.calls == 0, "invalid duration has no filesystem side effects")

let hugeTimestampFiles = NoTouchFiles()
let hugeTimestampPersistence = CapturePersistence(
    layout: validationLayout, fileOperations: hugeTimestampFiles
)
_ = expectFailure({
    _ = try hugeTimestampPersistence.persist(
        captureID: firstID,
        segments: [TranscriptSegment(timestamp: 1e300, speaker: "You", text: "unsafe")],
        audioFiles: [
            CapturedAudioFile(
                destination: validDestinations[0],
                duration: 1,
                ownership: validationOwnerships[0]
            ),
            CapturedAudioFile(
                destination: validDestinations[1],
                duration: 1,
                ownership: validationOwnerships[1]
            ),
        ],
        callDate: callDate,
        remoteLabel: "Remote"
    )
}, "huge finite timestamp must fail")
require(hugeTimestampFiles.calls == 0, "huge timestamp has no filesystem side effects")

// Fresh nested parents are created one component at a time.
let freshLayout = try makeLayout("fresh")
defer { try? FileManager.default.removeItem(at: freshLayout.hubRoot) }
let freshPersistence = CapturePersistence(layout: freshLayout)
let freshDestinations = CaptureAudioRole.allCases.map {
    freshLayout.audioDestination(captureID: firstID, callDate: callDate, role: $0)
}
try freshPersistence.prepareForRecording(
    captureID: firstID, callDate: callDate, destinations: freshDestinations
)
require(FileManager.default.fileExists(atPath: freshLayout.audioDirectory.path), "audio tree created")
require(FileManager.default.fileExists(atPath: freshLayout.transcriptsDirectory.path), "transcript tree created")

// Symlinked components, leaf symlinks, and escaping custom parents are rejected.
let symlinkRoot = try makeLayout("parent-symlink")
defer { try? FileManager.default.removeItem(at: symlinkRoot.hubRoot) }
let outside = FileManager.default.temporaryDirectory
    .appendingPathComponent("ZenithCaptureHarness-outside-\(UUID())", isDirectory: true)
try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: outside) }
try FileManager.default.createSymbolicLink(
    at: symlinkRoot.hubRoot.appendingPathComponent("assets"),
    withDestinationURL: outside
)
let symlinkDestinations = CaptureAudioRole.allCases.map {
    symlinkRoot.audioDestination(captureID: firstID, callDate: callDate, role: $0)
}
_ = expectFailure({
    try CapturePersistence(layout: symlinkRoot).prepareForRecording(
        captureID: firstID, callDate: callDate, destinations: symlinkDestinations
    )
}, "symlinked parent must fail")
require(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("audio").path),
        "symlink target is not modified")

let stageSymlinkLayout = try makeLayout("stage-symlink")
defer { try? FileManager.default.removeItem(at: stageSymlinkLayout.hubRoot) }
var symlinkAudio = try seedAudio(stageSymlinkLayout, captureID: firstID, callDate: callDate)
let externalFile = outside.appendingPathComponent("external.wav")
try Data("outside".utf8).write(to: externalFile)
try FileManager.default.removeItem(at: symlinkAudio[0].destination.stagingURL)
try FileManager.default.createSymbolicLink(
    at: symlinkAudio[0].destination.stagingURL,
    withDestinationURL: externalFile
)
_ = expectFailure({
    _ = try CapturePersistence(layout: stageSymlinkLayout).persist(
        captureID: firstID, segments: [], audioFiles: symlinkAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "staged audio symlink must fail")
let externalData = try Data(contentsOf: externalFile)
require(externalData == Data("outside".utf8), "symlink target preserved")

let escapeRoot = try makeLayout("escape")
defer { try? FileManager.default.removeItem(at: escapeRoot.hubRoot) }
let escapingLayout = CaptureStorageLayout(
    hubRoot: escapeRoot.hubRoot,
    transcriptsDirectory: escapeRoot.transcriptsDirectory,
    audioDirectory: outside.appendingPathComponent("escaped-audio"),
    databaseURL: escapeRoot.databaseURL
)
let escapingDestinations = CaptureAudioRole.allCases.map {
    escapingLayout.audioDestination(captureID: firstID, callDate: callDate, role: $0)
}
_ = expectFailure({
    try CapturePersistence(layout: escapingLayout).prepareForRecording(
        captureID: firstID, callDate: callDate, destinations: escapingDestinations
    )
}, "escaping audio parent must fail")

let dbSymlinkLayout = try makeLayout("db-symlink")
defer { try? FileManager.default.removeItem(at: dbSymlinkLayout.hubRoot) }
try FileManager.default.createDirectory(
    at: dbSymlinkLayout.databaseURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
let externalDB = outside.appendingPathComponent("external.db")
try Data("not-a-db".utf8).write(to: externalDB)
try FileManager.default.createSymbolicLink(
    at: dbSymlinkLayout.databaseURL,
    withDestinationURL: externalDB
)
let dbSymlinkDestinations = CaptureAudioRole.allCases.map {
    dbSymlinkLayout.audioDestination(captureID: firstID, callDate: callDate, role: $0)
}
_ = expectFailure({
    try CapturePersistence(layout: dbSymlinkLayout).prepareForRecording(
        captureID: firstID, callDate: callDate, destinations: dbSymlinkDestinations
    )
}, "database leaf symlink must fail")

// Versioned migration preserves legacy NULL identities, repeats, and rejects newer schemas.
let legacyLayout = try makeLayout("legacy")
defer { try? FileManager.default.removeItem(at: legacyLayout.hubRoot) }
try FileManager.default.createDirectory(
    at: legacyLayout.databaseURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
var legacyDB: OpaquePointer?
require(sqlite3_open(legacyLayout.databaseURL.path, &legacyDB) == SQLITE_OK, "open legacy DB")
execSQL(legacyDB, """
CREATE TABLE assets (
 id INTEGER PRIMARY KEY AUTOINCREMENT, type TEXT NOT NULL, path TEXT NOT NULL UNIQUE,
 created_at TEXT NOT NULL, source TEXT NOT NULL DEFAULT '', speaker TEXT,
 status TEXT NOT NULL DEFAULT 'raw', related_note TEXT,
 related_asset_ids TEXT NOT NULL DEFAULT '[]', duration_seconds REAL, summary TEXT
);
INSERT INTO assets (type,path,created_at,source,speaker,status)
VALUES ('audio','legacy.wav','2020-01-01T00:00:00Z','facetime','historical-role','raw');
""")
sqlite3_close(legacyDB)
let migrated = try makeStore(legacyLayout)
let migratedVersion = try migrated.schemaVersion()
require(migratedVersion == AssetStore.supportedSchemaVersion, "version advanced")
let legacyRows = try migrated.records()
require(legacyRows.count == 1 && legacyRows[0].captureID == nil, "legacy NULL ID retained")
require(legacyRows[0].role == nil, "historical legacy speaker remains readable")
let reopened = try makeStore(legacyLayout)
let reopenedVersion = try reopened.schemaVersion()
let reopenedRows = try reopened.records()
require(reopenedVersion == AssetStore.supportedSchemaVersion, "repeat open idempotent")
require(reopenedRows == legacyRows, "repeat open preserves rows")

let newerLayout = try makeLayout("newer")
defer { try? FileManager.default.removeItem(at: newerLayout.hubRoot) }
try FileManager.default.createDirectory(
    at: newerLayout.databaseURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)
var newerDB: OpaquePointer?
require(sqlite3_open(newerLayout.databaseURL.path, &newerDB) == SQLITE_OK, "open newer DB")
execSQL(newerDB, "PRAGMA user_version = 2")
sqlite3_close(newerDB)
do {
    _ = try makeStore(newerLayout)
    require(false, "newer schema must be rejected")
} catch {
    require(error.localizedDescription.contains("newer than supported"), "newer error is explicit")
}

// Successful persistence creates strict symmetric rows and safe YAML.
let successLayout = try makeLayout("success")
defer { try? FileManager.default.removeItem(at: successLayout.hubRoot) }
let successAudio = try seedAudio(successLayout, captureID: firstID, callDate: callDate)
let successStore = try makeStore(successLayout)
let successPersistence = CapturePersistence(
    layout: successLayout, storeFactory: { _, _ in successStore }
)
let bundle = try successPersistence.persist(
    captureID: firstID, segments: [], audioFiles: successAudio,
    callDate: callDate, remoteLabel: "Eve\"\nstatus: processed\\admin\t"
)
require(bundle.audio.count == 2, "two audio artifacts")
let rows = try successStore.records(captureID: firstID)
require(rows.count == 3, "three rows")
let transcript = rows.first { $0.type == "transcript" }!
let audioRows = rows.filter { $0.type == "audio" }
require(Set(transcript.relatedAssetIDs) == Set(audioRows.map(\.id)), "transcript links audio")
require(audioRows.allSatisfy { $0.relatedAssetIDs == [transcript.id] }, "audio links transcript")
let markdown = try String(contentsOf: bundle.transcriptURL, encoding: .utf8)
require(markdown.contains("  remote: \"Eve\\\"\\nstatus: processed\\\\admin\\t\""),
        "remote label is one YAML scalar")

// Recorder-time ownership, not a fresh save-time stat, rejects a replacement
// made after recording and preserves it for recovery.
let recordingReplacementLayout = try makeLayout("recording-replacement")
defer { try? FileManager.default.removeItem(at: recordingReplacementLayout.hubRoot) }
let recordingReplacementAudio = try seedAudio(
    recordingReplacementLayout, captureID: firstID, callDate: callDate
)
let recordingOriginal = recordingReplacementAudio[0].destination.stagingURL
let recordingReplacementSource = recordingOriginal.deletingLastPathComponent()
    .appendingPathComponent(".recording-replacement-\(UUID())")
let recordingReplacementData = Data("replacement after recording".utf8)
try recordingReplacementData.write(to: recordingReplacementSource)
try FileManager.default.removeItem(at: recordingOriginal)
try FileManager.default.moveItem(at: recordingReplacementSource, to: recordingOriginal)
let recordingReplacementStore = try makeStore(recordingReplacementLayout)
let recordingReplacementFailure = expectFailure({
    _ = try CapturePersistence(
        layout: recordingReplacementLayout,
        storeFactory: { _, _ in recordingReplacementStore }
    ).persist(
        captureID: firstID,
        segments: [],
        audioFiles: recordingReplacementAudio,
        callDate: callDate,
        remoteLabel: "Remote"
    )
}, "recording-time replacement must fail save")
require(
    recordingReplacementFailure.localizedDescription.contains("recorder-created identity"),
    "save checks the recorder-created inode"
)
let recordingReplacementRows = try recordingReplacementStore.records(captureID: firstID)
require(recordingReplacementRows.isEmpty, "recording-time replacement writes no rows")
let preservedRecordingReplacement = try Data(contentsOf: recordingOriginal)
require(
    preservedRecordingReplacement == recordingReplacementData,
    "recording-time replacement is preserved"
)
require(
    recordingReplacementFailure.residualURLs.contains(recordingOriginal),
    "recording-time replacement is reported for recovery"
)

// A preexisting final collision is never replaced or indexed.
let collisionLayout = try makeLayout("collision")
defer { try? FileManager.default.removeItem(at: collisionLayout.hubRoot) }
let collisionAudio = try seedAudio(collisionLayout, captureID: firstID, callDate: callDate)
let collisionURL = collisionAudio[0].destination.finalURL
try Data("preexisting".utf8).write(to: collisionURL)
let collisionFailure = expectFailure({
    _ = try CapturePersistence(layout: collisionLayout).persist(
        captureID: firstID, segments: [], audioFiles: collisionAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "preexisting final must fail")
let collisionData = try Data(contentsOf: collisionURL)
require(collisionData == Data("preexisting".utf8), "preexisting final is preserved")
require(!collisionFailure.residualURLs.contains(collisionURL), "preexisting file is not claimed")

// A database collision rolls back only this capture and preserves unrelated rows.
let unrelatedLayout = try makeLayout("unrelated")
defer { try? FileManager.default.removeItem(at: unrelatedLayout.hubRoot) }
let unrelatedAudio = try seedAudio(unrelatedLayout, captureID: firstID, callDate: callDate)
let conflictingPath = try unrelatedLayout.relativePath(
    for: unrelatedAudio[0].destination.finalURL
)
let unrelatedStore = try makeStore(unrelatedLayout)
let unrelatedDraft = CaptureRegistrationDraft(
    captureID: secondID,
    transcriptPath: "capture/transcripts/unrelated.md",
    createdAt: "2024-01-01T00:00:00Z",
    audio: [
        CaptureAudioRegistrationDraft(path: conflictingPath, role: .you, duration: 1),
        CaptureAudioRegistrationDraft(
            path: "assets/audio/unrelated-remote.wav", role: .remote, duration: 1
        ),
    ]
)
guard case .committed = try unrelatedStore.registerCapture(unrelatedDraft, publishFiles: {}) else {
    require(false, "unrelated seed must commit")
    exit(1)
}
let unrelatedBefore = try unrelatedStore.records()
_ = expectFailure({
    _ = try CapturePersistence(
        layout: unrelatedLayout, storeFactory: { _, _ in unrelatedStore }
    ).persist(
        captureID: firstID, segments: [], audioFiles: unrelatedAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "database path collision must fail")
let unrelatedAfter = try unrelatedStore.records()
let failedCaptureRows = try unrelatedStore.records(captureID: firstID)
require(unrelatedAfter == unrelatedBefore, "unrelated rows are preserved exactly")
require(failedCaptureRows.isEmpty, "failed capture adds no rows")
require(unrelatedAudio.allSatisfy {
    FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
}, "database failure leaves staged audio available")

// A forward move failure rolls back rows and compensates the completed move.
let moveLayout = try makeLayout("move-failure")
defer { try? FileManager.default.removeItem(at: moveLayout.hubRoot) }
let moveAudio = try seedAudio(moveLayout, captureID: firstID, callDate: callDate)
let moveStore = try makeStore(moveLayout)
_ = expectFailure({
    _ = try CapturePersistence(
        layout: moveLayout,
        fileOperations: FailSecondMoveFiles(),
        storeFactory: { _, _ in moveStore }
    ).persist(
        captureID: firstID, segments: [], audioFiles: moveAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "second forward move must fail")
let moveRows = try moveStore.records(captureID: firstID)
require(moveRows.isEmpty, "move failure rolls rows back")
require(moveAudio.allSatisfy {
    FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
        && !FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
}, "successful earlier move is compensated")

// A compensation failure reports only the final and staging files that survive.
let cleanupLayout = try makeLayout("cleanup-failure")
defer { try? FileManager.default.removeItem(at: cleanupLayout.hubRoot) }
let cleanupAudio = try seedAudio(cleanupLayout, captureID: firstID, callDate: callDate)
let cleanupStore = try makeStore(cleanupLayout)
let cleanupFailure = expectFailure({
    _ = try CapturePersistence(
        layout: cleanupLayout,
        fileOperations: FailSecondMoveAndCompensationFiles(),
        storeFactory: { _, _ in cleanupStore }
    ).persist(
        captureID: firstID, segments: [], audioFiles: cleanupAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "failed compensation must remain incomplete")
let cleanupRows = try cleanupStore.records(captureID: firstID)
require(cleanupRows.isEmpty, "cleanup failure rolls rows back")
require(
    Set(cleanupFailure.residualURLs) == Set([
        cleanupAudio[0].destination.finalURL,
        cleanupAudio[1].destination.stagingURL,
    ]),
    "cleanup failure reports exact surviving artifacts"
)

// If a previously verified final is replaced before later compensation, its
// different inode makes it unowned: preserve it at final and report it.
let replacementLayout = try makeLayout("replacement-before-compensation")
defer { try? FileManager.default.removeItem(at: replacementLayout.hubRoot) }
let replacementAudio = try seedAudio(
    replacementLayout, captureID: firstID, callDate: callDate
)
let replacementStore = try makeStore(replacementLayout)
let replacementFiles = ReplacePublishedFinalThenFailFiles(
    firstFinal: replacementAudio[0].destination.finalURL
)
let replacementFailure = expectFailure({
    _ = try CapturePersistence(
        layout: replacementLayout,
        fileOperations: replacementFiles,
        storeFactory: { _, _ in replacementStore }
    ).persist(
        captureID: firstID,
        segments: [],
        audioFiles: replacementAudio,
        callDate: callDate,
        remoteLabel: "Remote"
    )
}, "replacement before compensation must remain incomplete")
let replacementRows = try replacementStore.records(captureID: firstID)
require(replacementRows.isEmpty, "replacement race rolls database rows back")
let preservedReplacement = try Data(contentsOf: replacementAudio[0].destination.finalURL)
require(
    preservedReplacement == replacementFiles.replacementData,
    "replacement final is preserved without overwrite or restaging"
)
require(
    !FileManager.default.fileExists(atPath: replacementAudio[0].destination.stagingURL.path),
    "unowned replacement is not moved back to the owned staging path"
)
require(
    Set(replacementFailure.residualURLs) == Set([
        replacementAudio[0].destination.finalURL,
        replacementAudio[1].destination.stagingURL,
    ]),
    "replacement race reports the exact final and staging residuals"
)

// Reusing a CaptureID is rejected even when paths differ.
let reused = CaptureRegistrationDraft(
    captureID: firstID,
    transcriptPath: "capture/transcripts/reused.md",
    createdAt: "2024-01-01T00:00:00Z",
    audio: [
        CaptureAudioRegistrationDraft(path: "assets/audio/reused-you.wav", role: .you, duration: 1),
        CaptureAudioRegistrationDraft(path: "assets/audio/reused-remote.wav", role: .remote, duration: 1),
    ]
)
let reuseOutcome = try successStore.registerCapture(reused, publishFiles: {})
guard case let .notCommitted(reuseDetail) = reuseOutcome else {
    require(false, "CaptureID reuse must not commit")
    exit(1)
}
require(reuseDetail.contains("already registered"), "reuse failure is explicit")
let afterReuseRows = try successStore.records(captureID: firstID)
require(afterReuseRows.count == 3, "reuse adds no rows")

// A write-then-throw boundary reports the transcript staging side effect.
let writeLayout = try makeLayout("write-then-throw")
defer { try? FileManager.default.removeItem(at: writeLayout.hubRoot) }
let writeAudio = try seedAudio(writeLayout, captureID: firstID, callDate: callDate)
let writeFailure = expectFailure({
    _ = try CapturePersistence(
        layout: writeLayout,
        fileOperations: WriteThenThrowFiles()
    ).persist(
        captureID: firstID, segments: [], audioFiles: writeAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "write-then-throw must fail")
let writeTranscript = writeLayout.transcriptURLs(captureID: firstID, callDate: callDate).staging
require(writeFailure.residualURLs.contains(writeTranscript), "created transcript stage is reported")

// Swapping a validated stage before move is detected by inode/device identity.
let swapLayout = try makeLayout("swap")
defer { try? FileManager.default.removeItem(at: swapLayout.hubRoot) }
let swapAudio = try seedAudio(swapLayout, captureID: firstID, callDate: callDate)
let swapStore = try makeStore(swapLayout)
let swapFailure = expectFailure({
    _ = try CapturePersistence(
        layout: swapLayout,
        fileOperations: SwapAfterValidationFiles(target: swapAudio[0].destination.stagingURL),
        storeFactory: { _, _ in swapStore }
    ).persist(
        captureID: firstID, segments: [], audioFiles: swapAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "staging swap must fail")
require(swapFailure.localizedDescription.contains("changed after validation"), "swap reason exposed")
let swapRows = try swapStore.records(captureID: firstID)
require(swapRows.isEmpty, "swap rolls rows back")

// A stage swapped inside moveItem is detected after publication. The replacement
// remains untouched as a reported residual and never gains committed rows.
let lateSwapLayout = try makeLayout("inside-move-swap")
defer { try? FileManager.default.removeItem(at: lateSwapLayout.hubRoot) }
let lateSwapAudio = try seedAudio(lateSwapLayout, captureID: firstID, callDate: callDate)
let lateSwapStore = try makeStore(lateSwapLayout)
let lateSwapFiles = SwapInsideMoveFiles(target: lateSwapAudio[0].destination.stagingURL)
let lateSwapFailure = expectFailure({
    _ = try CapturePersistence(
        layout: lateSwapLayout,
        fileOperations: lateSwapFiles,
        storeFactory: { _, _ in lateSwapStore }
    ).persist(
        captureID: firstID, segments: [], audioFiles: lateSwapAudio,
        callDate: callDate, remoteLabel: "Remote"
    )
}, "inside-move stage replacement must fail")
require(
    lateSwapFailure.localizedDescription.contains("identity differs"),
    "inside-move replacement is rejected by the post-move identity check"
)
let lateSwapRows = try lateSwapStore.records(captureID: firstID)
require(lateSwapRows.isEmpty, "inside-move replacement commits no rows")
let lateReplacementData = try Data(contentsOf: lateSwapAudio[0].destination.finalURL)
require(
    lateReplacementData == lateSwapFiles.replacementData,
    "unowned published replacement is not overwritten or compensated"
)
require(
    lateSwapFailure.residualURLs.contains(lateSwapAudio[0].destination.finalURL),
    "unowned published replacement is reported as a residual"
)

// A store factory that swaps the pinned assets parent before SQLite open is
// rejected before it can create an escaped database or publish a final file.
let parentSwapLayout = try makeLayout("store-parent-swap")
defer { try? FileManager.default.removeItem(at: parentSwapLayout.hubRoot) }
let parentSwapPersistence = CapturePersistence(layout: parentSwapLayout)
let parentSwapDestinations = CaptureAudioRole.allCases.map {
    parentSwapLayout.audioDestination(captureID: firstID, callDate: callDate, role: $0)
}
let parentSwapAuthorization = try parentSwapPersistence.prepareForRecording(
    captureID: firstID,
    callDate: callDate,
    destinations: parentSwapDestinations
)
let parentSwapAudio = try seedAudio(
    parentSwapLayout, captureID: firstID, callDate: callDate
)
let escapedRoot = FileManager.default.temporaryDirectory
    .appendingPathComponent("ZenithCaptureHarness-parent-escape-\(UUID())", isDirectory: true)
try FileManager.default.createDirectory(at: escapedRoot, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: escapedRoot) }
let pinnedAssets = parentSwapLayout.databaseURL.deletingLastPathComponent()
let escapedAssets = escapedRoot.appendingPathComponent("assets", isDirectory: true)
var parentWasSwapped = false
let parentSwapFailure = expectFailure({
    _ = try CapturePersistence(
        layout: parentSwapLayout,
        storeFactory: { databaseURL, databaseAuthorization in
            parentWasSwapped = true
            try FileManager.default.moveItem(at: pinnedAssets, to: escapedAssets)
            try FileManager.default.createSymbolicLink(
                at: pinnedAssets,
                withDestinationURL: escapedAssets
            )
            return try AssetStore(
                databaseURL: databaseURL,
                authorization: databaseAuthorization
            )
        }
    ).persist(
        captureID: firstID,
        segments: [],
        audioFiles: parentSwapAudio,
        callDate: callDate,
        remoteLabel: "Remote",
        storageAuthorization: parentSwapAuthorization
    )
}, "database parent replacement must fail before SQLite open")
require(parentWasSwapped, "parent-swap fault reached the store factory")
require(
    parentSwapFailure.localizedDescription.contains("identity changed"),
    "database parent replacement is rejected by its pinned identity"
)
require(
    !FileManager.default.fileExists(atPath: escapedAssets.appendingPathComponent("assets.db").path),
    "parent replacement creates no escaped database"
)
require(parentSwapAudio.allSatisfy {
    !FileManager.default.fileExists(atPath: escapedAssets
        .appendingPathComponent("audio")
        .appendingPathComponent($0.destination.finalURL.lastPathComponent).path)
}, "parent replacement publishes no escaped final audio")

// Swapping the assets parent inside moveItem is detected by the post-move pin
// check even though the final retains the original staged inode.
let moveParentLayout = try makeLayout("move-parent-swap")
defer { try? FileManager.default.removeItem(at: moveParentLayout.hubRoot) }
let moveParentAudio = try seedAudio(
    moveParentLayout, captureID: firstID, callDate: callDate
)
let moveParentStore = try makeStore(moveParentLayout)
let moveParentEscape = FileManager.default.temporaryDirectory
    .appendingPathComponent("ZenithCaptureHarness-move-parent-\(UUID())", isDirectory: true)
try FileManager.default.createDirectory(at: moveParentEscape, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: moveParentEscape) }
let moveParentAssets = moveParentLayout.databaseURL.deletingLastPathComponent()
let movedAssets = moveParentEscape.appendingPathComponent("assets", isDirectory: true)
let moveParentFiles = SwapParentInsideMoveFiles(
    pinnedParent: moveParentAssets,
    escapedParent: movedAssets
)
let moveParentFailure = expectFailure({
    _ = try CapturePersistence(
        layout: moveParentLayout,
        fileOperations: moveParentFiles,
        storeFactory: { _, _ in moveParentStore }
    ).persist(
        captureID: firstID,
        segments: [],
        audioFiles: moveParentAudio,
        callDate: callDate,
        remoteLabel: "Remote"
    )
}, "parent swap inside move must fail")
let moveParentRows = try moveParentStore.records(captureID: firstID)
require(moveParentRows.isEmpty, "move-time parent swap commits no rows")
require(
    FileManager.default.fileExists(atPath: movedAssets
        .appendingPathComponent("audio")
        .appendingPathComponent(moveParentAudio[0].destination.finalURL.lastPathComponent).path),
    "move-time parent swap preserves the escaped final for reconciliation"
)
require(
    moveParentFailure.residualURLs.contains(moveParentAudio[0].destination.finalURL),
    "move-time parent swap reports the final residual"
)
require(
    moveParentFailure.residualURLs.contains(moveParentLayout.databaseURL),
    "move-time parent swap reports the displaced database"
)

// Owned discard moves to a unique quarantine, verifies the same inode, deletes
// it, and treats a repeated call with the already-missing original as complete.
let cleanupSuccessLayout = try makeLayout("cleanup-success")
defer { try? FileManager.default.removeItem(at: cleanupSuccessLayout.hubRoot) }
let cleanupSuccessAudio = try seedAudio(
    cleanupSuccessLayout, captureID: firstID, callDate: callDate
)
let cleanupSuccessPersistence = CapturePersistence(
    layout: cleanupSuccessLayout,
    quarantineIDFactory: {
        UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    }
)
let cleanupSuccessAuthorization = try cleanupSuccessPersistence.prepareStorage()
let cleanupSuccessOwnership = cleanupSuccessAudio[0].ownership!
let firstCleanup = cleanupSuccessPersistence.discardCapturedAudio(
    ownerships: [cleanupSuccessOwnership],
    unownedURLs: [],
    storageAuthorization: cleanupSuccessAuthorization
)
require(firstCleanup.isComplete, "owned audio cleanup completes")
require(
    !FileManager.default.fileExists(atPath: cleanupSuccessOwnership.url.path),
    "owned audio original is deleted through quarantine"
)
let repeatedCleanup = cleanupSuccessPersistence.discardCapturedAudio(
    ownerships: [cleanupSuccessOwnership],
    unownedURLs: [],
    storageAuthorization: cleanupSuccessAuthorization
)
require(repeatedCleanup.isComplete, "already-missing owned audio cleanup is idempotent")

// Replacing the recorder-owned file before discard preserves the replacement
// at the original path and reports incomplete without creating a quarantine.
let cleanupReplacementLayout = try makeLayout("cleanup-replacement")
defer { try? FileManager.default.removeItem(at: cleanupReplacementLayout.hubRoot) }
let cleanupReplacementAudio = try seedAudio(
    cleanupReplacementLayout, captureID: firstID, callDate: callDate
)
let cleanupReplacementPersistence = CapturePersistence(layout: cleanupReplacementLayout)
let cleanupReplacementAuthorization = try cleanupReplacementPersistence.prepareStorage()
let cleanupReplacementOwnership = cleanupReplacementAudio[0].ownership!
let cleanupReplacementSource = cleanupReplacementOwnership.url.deletingLastPathComponent()
    .appendingPathComponent(".discard-replacement-\(UUID())")
let cleanupReplacementData = Data("replacement before discard".utf8)
try cleanupReplacementData.write(to: cleanupReplacementSource)
try FileManager.default.removeItem(at: cleanupReplacementOwnership.url)
try FileManager.default.moveItem(
    at: cleanupReplacementSource,
    to: cleanupReplacementOwnership.url
)
let replacementCleanup = cleanupReplacementPersistence.discardCapturedAudio(
    ownerships: [cleanupReplacementOwnership],
    unownedURLs: [],
    storageAuthorization: cleanupReplacementAuthorization
)
require(
    replacementCleanup.residualURLs == [cleanupReplacementOwnership.url],
    "replacement before discard reports the original path"
)
let replacementBeforeDiscardData = try Data(contentsOf: cleanupReplacementOwnership.url)
require(
    replacementBeforeDiscardData == cleanupReplacementData,
    "replacement before discard is preserved"
)

// Batch discard keeps the first source cleaned when the second source was
// replaced, while preserving/reporting only that second replacement.
let cleanupBatchLayout = try makeLayout("cleanup-batch-partial")
defer { try? FileManager.default.removeItem(at: cleanupBatchLayout.hubRoot) }
let cleanupBatchAudio = try seedAudio(
    cleanupBatchLayout, captureID: firstID, callDate: callDate
)
let cleanupBatchPersistence = CapturePersistence(layout: cleanupBatchLayout)
let cleanupBatchAuthorization = try cleanupBatchPersistence.prepareStorage()
let cleanupBatchSecond = cleanupBatchAudio[1].ownership!
let cleanupBatchReplacementSource = cleanupBatchSecond.url.deletingLastPathComponent()
    .appendingPathComponent(".batch-second-replacement-\(UUID())")
let cleanupBatchReplacementData = Data("second source replacement".utf8)
try cleanupBatchReplacementData.write(to: cleanupBatchReplacementSource)
try FileManager.default.removeItem(at: cleanupBatchSecond.url)
try FileManager.default.moveItem(
    at: cleanupBatchReplacementSource,
    to: cleanupBatchSecond.url
)
let cleanupBatchResult = cleanupBatchPersistence.discardCapturedAudio(
    ownerships: cleanupBatchAudio.map { $0.ownership! },
    unownedURLs: [],
    storageAuthorization: cleanupBatchAuthorization
)
require(
    !FileManager.default.fileExists(atPath: cleanupBatchAudio[0].ownership!.url.path),
    "batch cleanup leaves the first owned source deleted"
)
require(
    cleanupBatchResult.residualURLs == [cleanupBatchSecond.url],
    "batch cleanup reports only the replaced second source"
)
let cleanupBatchPreserved = try Data(contentsOf: cleanupBatchSecond.url)
require(
    cleanupBatchPreserved == cleanupBatchReplacementData,
    "batch cleanup preserves the second-source replacement"
)

// A replacement installed inside the quarantine move is preserved at the
// actual quarantine path and reported exactly; cleanup never unlinks it.
let cleanupMoveSwapLayout = try makeLayout("cleanup-move-swap")
defer { try? FileManager.default.removeItem(at: cleanupMoveSwapLayout.hubRoot) }
let cleanupMoveSwapAudio = try seedAudio(
    cleanupMoveSwapLayout, captureID: firstID, callDate: callDate
)
let cleanupMoveSwapOwnership = cleanupMoveSwapAudio[0].ownership!
let cleanupMoveSwapFiles = SwapInsideMoveFiles(target: cleanupMoveSwapOwnership.url)
let cleanupMoveSwapPersistence = CapturePersistence(
    layout: cleanupMoveSwapLayout,
    fileOperations: cleanupMoveSwapFiles,
    quarantineIDFactory: {
        UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
    }
)
let cleanupMoveSwapAuthorization = try cleanupMoveSwapPersistence.prepareStorage()
let moveSwapCleanup = cleanupMoveSwapPersistence.discardCapturedAudio(
    ownerships: [cleanupMoveSwapOwnership],
    unownedURLs: [],
    storageAuthorization: cleanupMoveSwapAuthorization
)
require(moveSwapCleanup.residualURLs.count == 1, "move-time replacement has one residual")
let moveSwapQuarantine = moveSwapCleanup.residualURLs[0]
require(
    moveSwapQuarantine.lastPathComponent.hasSuffix(".quarantine"),
    "move-time replacement reports its quarantine path"
)
let moveSwapReplacementData = try Data(contentsOf: moveSwapQuarantine)
require(
    moveSwapReplacementData == cleanupMoveSwapFiles.replacementData,
    "replacement inside quarantine move is preserved"
)

// A parent swap inside the quarantine move prevents deletion and returns the
// surviving quarantine locator under the now-invalid parent.
let cleanupParentLayout = try makeLayout("cleanup-parent-swap")
defer { try? FileManager.default.removeItem(at: cleanupParentLayout.hubRoot) }
let cleanupParentAudio = try seedAudio(
    cleanupParentLayout, captureID: firstID, callDate: callDate
)
let cleanupParentOwnership = cleanupParentAudio[0].ownership!
let cleanupParentEscape = FileManager.default.temporaryDirectory
    .appendingPathComponent("ZenithCaptureHarness-cleanup-parent-\(UUID())", isDirectory: true)
try FileManager.default.createDirectory(at: cleanupParentEscape, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: cleanupParentEscape) }
let cleanupParentAssets = cleanupParentLayout.databaseURL.deletingLastPathComponent()
let cleanupMovedAssets = cleanupParentEscape.appendingPathComponent("assets", isDirectory: true)
let cleanupParentFiles = SwapParentInsideMoveFiles(
    pinnedParent: cleanupParentAssets,
    escapedParent: cleanupMovedAssets
)
let cleanupParentPersistence = CapturePersistence(
    layout: cleanupParentLayout,
    fileOperations: cleanupParentFiles,
    quarantineIDFactory: {
        UUID(uuidString: "10000000-0000-0000-0000-000000000003")!
    }
)
let cleanupParentAuthorization = try cleanupParentPersistence.prepareStorage()
let parentSwapCleanup = cleanupParentPersistence.discardCapturedAudio(
    ownerships: [cleanupParentOwnership],
    unownedURLs: [],
    storageAuthorization: cleanupParentAuthorization
)
require(parentSwapCleanup.residualURLs.count == 1, "cleanup parent swap has one residual")
let parentSwapQuarantine = parentSwapCleanup.residualURLs[0]
require(
    parentSwapQuarantine.lastPathComponent.hasSuffix(".quarantine"),
    "cleanup parent swap reports the actual quarantine"
)
require(
    FileManager.default.fileExists(atPath: parentSwapQuarantine.path),
    "cleanup parent swap preserves the quarantined owned file"
)

// Reported move/remove errors are reconciled against the exact postcondition:
// completed side effects are accepted, while a surviving owned quarantine is
// preserved and reported.
let cleanupMoveThrowLayout = try makeLayout("cleanup-move-throw")
defer { try? FileManager.default.removeItem(at: cleanupMoveThrowLayout.hubRoot) }
let cleanupMoveThrowAudio = try seedAudio(
    cleanupMoveThrowLayout, captureID: firstID, callDate: callDate
)
let cleanupMoveThrowFiles = MoveThenThrowFiles()
let cleanupMoveThrowPersistence = CapturePersistence(
    layout: cleanupMoveThrowLayout,
    fileOperations: cleanupMoveThrowFiles
)
let cleanupMoveThrowAuthorization = try cleanupMoveThrowPersistence.prepareStorage()
let moveThrowCleanup = cleanupMoveThrowPersistence.discardCapturedAudio(
    ownerships: [cleanupMoveThrowAudio[0].ownership!],
    unownedURLs: [],
    storageAuthorization: cleanupMoveThrowAuthorization
)
require(moveThrowCleanup.isComplete, "move-then-throw reconciles and completes deletion")

let cleanupRemoveThrowLayout = try makeLayout("cleanup-remove-throw")
defer { try? FileManager.default.removeItem(at: cleanupRemoveThrowLayout.hubRoot) }
let cleanupRemoveThrowAudio = try seedAudio(
    cleanupRemoveThrowLayout, captureID: firstID, callDate: callDate
)
let cleanupRemoveThrowFiles = RemoveThenThrowFiles()
let cleanupRemoveThrowPersistence = CapturePersistence(
    layout: cleanupRemoveThrowLayout,
    fileOperations: cleanupRemoveThrowFiles
)
let cleanupRemoveThrowAuthorization = try cleanupRemoveThrowPersistence.prepareStorage()
let removeThrowCleanup = cleanupRemoveThrowPersistence.discardCapturedAudio(
    ownerships: [cleanupRemoveThrowAudio[0].ownership!],
    unownedURLs: [],
    storageAuthorization: cleanupRemoveThrowAuthorization
)
require(removeThrowCleanup.isComplete, "remove-then-throw reconciles missing postcondition")

let cleanupRemoveFailLayout = try makeLayout("cleanup-remove-fail")
defer { try? FileManager.default.removeItem(at: cleanupRemoveFailLayout.hubRoot) }
let cleanupRemoveFailAudio = try seedAudio(
    cleanupRemoveFailLayout, captureID: firstID, callDate: callDate
)
let cleanupRemoveFailFiles = FailRemoveFiles()
let cleanupRemoveFailPersistence = CapturePersistence(
    layout: cleanupRemoveFailLayout,
    fileOperations: cleanupRemoveFailFiles
)
let cleanupRemoveFailAuthorization = try cleanupRemoveFailPersistence.prepareStorage()
let removeFailCleanup = cleanupRemoveFailPersistence.discardCapturedAudio(
    ownerships: [cleanupRemoveFailAudio[0].ownership!],
    unownedURLs: [],
    storageAuthorization: cleanupRemoveFailAuthorization
)
require(removeFailCleanup.residualURLs.count == 1, "remove failure reports quarantine")
require(
    FileManager.default.fileExists(atPath: removeFailCleanup.residualURLs[0].path),
    "remove failure preserves owned quarantine"
)

// With zero claimed files, an invalid parent still returns every unowned
// recorder-attempt URL even when its current lexical pathname appears missing.
let unownedInvalidLayout = try makeLayout("unowned-invalid-parent")
defer { try? FileManager.default.removeItem(at: unownedInvalidLayout.hubRoot) }
let unownedInvalidPersistence = CapturePersistence(layout: unownedInvalidLayout)
let unownedInvalidAuthorization = try unownedInvalidPersistence.prepareStorage()
let unownedInvalidURL = unownedInvalidLayout.audioDirectory
    .appendingPathComponent("unowned-recorder-attempt.wav")
try Data("unowned".utf8).write(to: unownedInvalidURL)
let unownedInvalidEscape = FileManager.default.temporaryDirectory
    .appendingPathComponent("ZenithCaptureHarness-unowned-parent-\(UUID())", isDirectory: true)
try FileManager.default.createDirectory(at: unownedInvalidEscape, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: unownedInvalidEscape) }
let unownedInvalidAssets = unownedInvalidLayout.databaseURL.deletingLastPathComponent()
let unownedMovedAssets = unownedInvalidEscape.appendingPathComponent("assets", isDirectory: true)
try FileManager.default.moveItem(at: unownedInvalidAssets, to: unownedMovedAssets)
try FileManager.default.createDirectory(at: unownedInvalidAssets, withIntermediateDirectories: true)
let unownedInvalidCleanup = unownedInvalidPersistence.discardCapturedAudio(
    ownerships: [],
    unownedURLs: [unownedInvalidURL],
    storageAuthorization: unownedInvalidAuthorization
)
require(
    unownedInvalidCleanup.residualURLs == [unownedInvalidURL],
    "invalid parent conservatively reports an unowned missing lexical path"
)
require(
    FileManager.default.fileExists(atPath: unownedMovedAssets
        .appendingPathComponent("audio/unowned-recorder-attempt.wav").path),
    "invalid-parent unowned file is preserved outside the replaced path"
)

func runCommitFault(
    name: String,
    hooks: AssetStoreFaultHooks
) throws -> (CaptureStorageLayout, [CapturedAudioFile], AssetStore, Result<CaptureArtifactBundle, Error>) {
    let layout = try makeLayout(name)
    let audio = try seedAudio(layout, captureID: firstID, callDate: callDate)
    let store = try makeStore(layout, hooks: hooks)
    let persistence = CapturePersistence(layout: layout, storeFactory: { _, _ in store })
    do {
        let bundle = try persistence.persist(
            captureID: firstID, segments: [], audioFiles: audio,
            callDate: callDate, remoteLabel: "Remote"
        )
        return (layout, audio, store, .success(bundle))
    } catch {
        return (layout, audio, store, .failure(error))
    }
}

// Pre-commit failure: autocommit is false, rollback yields absent rows, files restage.
let precommit = try runCommitFault(
    name: "precommit",
    hooks: AssetStoreFaultHooks(beforeCommit: { throw Injected.failure })
)
defer { try? FileManager.default.removeItem(at: precommit.0.hubRoot) }
guard case .failure = precommit.3 else { require(false, "precommit must fail"); exit(1) }
let precommitRows = try precommit.2.records(captureID: firstID)
require(precommitRows.isEmpty, "precommit rows absent")
require(precommit.1.allSatisfy {
    FileManager.default.fileExists(atPath: $0.destination.stagingURL.path)
}, "precommit files restaged")

// A reported error after a real commit reconciles exact rows + finals as success.
let postcommit = try runCommitFault(
    name: "postcommit",
    hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { _ in throw Injected.failure })
)
defer { try? FileManager.default.removeItem(at: postcommit.0.hubRoot) }
guard case .success = postcommit.3 else { require(false, "exact postcommit state succeeds"); exit(1) }
let postcommitRows = try postcommit.2.records(captureID: firstID)
require(postcommitRows.count == 3, "postcommit exact rows retained")

// Mixed post-commit rows preserve database and final files without compensation.
let mixed = try runCommitFault(
    name: "mixed",
    hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { db in
        execSQL(db, "DELETE FROM assets WHERE id = (SELECT MIN(id) FROM assets)")
        throw Injected.failure
    })
)
defer { try? FileManager.default.removeItem(at: mixed.0.hubRoot) }
guard case let .failure(mixedError) = mixed.3,
      let mixedFailure = mixedError as? CapturePersistenceError
else { require(false, "mixed rows must fail"); exit(1) }
require(mixedFailure.residualURLs.contains(mixed.0.databaseURL), "mixed state reports DB")
require(mixed.1.allSatisfy {
    FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
}, "mixed state preserves finals")
let mixedRows = try mixed.2.records(captureID: firstID)
require(mixedRows.count == 2, "mixed rows remain evidence")

// A committed row with altered metadata is not misclassified as exact.
let metadata = try runCommitFault(
    name: "metadata-mismatch",
    hooks: AssetStoreFaultHooks(afterSuccessfulCommit: { db in
        execSQL(db, "UPDATE assets SET status = 'altered' WHERE id = (SELECT MIN(id) FROM assets)")
        throw Injected.failure
    })
)
defer { try? FileManager.default.removeItem(at: metadata.0.hubRoot) }
guard case let .failure(metadataError) = metadata.3,
      let metadataFailure = metadataError as? CapturePersistenceError
else { require(false, "metadata mismatch must fail"); exit(1) }
require(metadataFailure.residualURLs.contains(metadata.0.databaseURL), "metadata mismatch reports DB")
require(metadata.1.allSatisfy {
    FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
}, "metadata mismatch preserves finals")

// Rollback error leaves the transaction/files untouched and reports DB evidence.
let rollback = try runCommitFault(
    name: "rollback-error",
    hooks: AssetStoreFaultHooks(
        beforeCommit: { throw Injected.failure },
        beforeRollback: { throw Injected.failure }
    )
)
defer { try? FileManager.default.removeItem(at: rollback.0.hubRoot) }
guard case let .failure(rollbackError) = rollback.3,
      let rollbackFailure = rollbackError as? CapturePersistenceError
else { require(false, "rollback error must fail"); exit(1) }
require(rollbackFailure.residualURLs.contains(rollback.0.databaseURL), "rollback error reports DB")
require(rollback.1.allSatisfy {
    FileManager.default.fileExists(atPath: $0.destination.finalURL.path)
}, "rollback error preserves finals")
let rollbackRows = try rollback.2.records(captureID: firstID)
require(rollbackRows.count == 3, "unresolved rows remain visible")

// Corrupt non-NULL IDs and relationship JSON throw instead of degrading to nil/empty.
let corruptIDLayout = try makeLayout("corrupt-id")
defer { try? FileManager.default.removeItem(at: corruptIDLayout.hubRoot) }
let corruptIDAudio = try seedAudio(corruptIDLayout, captureID: secondID, callDate: callDate)
let corruptIDStore = try makeStore(corruptIDLayout)
_ = try CapturePersistence(
    layout: corruptIDLayout, storeFactory: { _, _ in corruptIDStore }
).persist(
    captureID: secondID, segments: [], audioFiles: corruptIDAudio,
    callDate: callDate, remoteLabel: "Remote"
)
var corruptDB: OpaquePointer?
require(sqlite3_open(corruptIDLayout.databaseURL.path, &corruptDB) == SQLITE_OK, "open corrupt DB")
execSQL(corruptDB, "UPDATE assets SET capture_id = 'not-a-uuid' WHERE id = (SELECT MIN(id) FROM assets)")
sqlite3_close(corruptDB)
do { _ = try corruptIDStore.records(); require(false, "corrupt capture ID must throw") } catch {}

var relationshipDB: OpaquePointer?
require(sqlite3_open(corruptIDLayout.databaseURL.path, &relationshipDB) == SQLITE_OK,
        "open relationship DB")
execSQL(relationshipDB, "UPDATE assets SET capture_id = NULL WHERE capture_id = 'not-a-uuid'")
execSQL(relationshipDB, "UPDATE assets SET related_asset_ids = 'not-json' WHERE id = (SELECT MAX(id) FROM assets)")
sqlite3_close(relationshipDB)
do { _ = try corruptIDStore.records(); require(false, "corrupt relationship JSON must throw") } catch {}

print("capture persistence harness passed")
'''


def test_capture_persistence_executes_at_real_swift_sqlite_filesystem_boundaries():
    swiftc = shutil.which("swiftc")
    if swiftc is None:
        pytest.skip("swiftc is required for the capture persistence harness")

    with tempfile.TemporaryDirectory(prefix="zenith-capture-persistence-") as temp:
        temp_path = Path(temp)
        main = temp_path / "main.swift"
        library = temp_path / "libZenithCaptureCore.dylib"
        module = temp_path / "ZenithCaptureCore.swiftmodule"
        executable = temp_path / "capture-persistence-tests"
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
        assert run_result.stdout.strip() == "capture persistence harness passed"
