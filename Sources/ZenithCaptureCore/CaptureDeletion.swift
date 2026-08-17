import Foundation

public struct CaptureRecycledItem: Equatable, Sendable {
    public let originalURL: URL
    public let recycledURL: URL?

    public init(originalURL: URL, recycledURL: URL?) {
        self.originalURL = originalURL
        self.recycledURL = recycledURL
    }
}

struct CaptureDeletionFileFailure: Equatable, Sendable {
    let path: String
    let detail: String
    let recoveryURL: URL?

    init(path: String, detail: String, recoveryURL: URL? = nil) {
        self.path = path
        self.detail = detail
        self.recoveryURL = recoveryURL
    }
}

struct CaptureDeletionFileDisposition: Equatable, Sendable {
    let movedItems: [CaptureRecycledItem]
    let alreadyMissingURLs: [URL]
    let failures: [CaptureDeletionFileFailure]
    let completedStoredPaths: [String]
    let storageAuthorizationChanged: Bool

    init(
        movedItems: [CaptureRecycledItem] = [],
        alreadyMissingURLs: [URL] = [],
        failures: [CaptureDeletionFileFailure] = [],
        completedStoredPaths: [String] = [],
        storageAuthorizationChanged: Bool = false
    ) {
        self.movedItems = movedItems
        self.alreadyMissingURLs = alreadyMissingURLs
        self.failures = failures
        self.completedStoredPaths = completedStoredPaths
        self.storageAuthorizationChanged = storageAuthorizationChanged
    }
}

enum CaptureDeletionStoreOutcome {
    case notIndexed
    case committed(removedRowCount: Int, files: CaptureDeletionFileDisposition)
    case committedAfterReportedError(
        removedRowCount: Int,
        files: CaptureDeletionFileDisposition,
        detail: String
    )
    case notCommitted(files: CaptureDeletionFileDisposition, detail: String)
    case reconciliationRequired(files: CaptureDeletionFileDisposition, detail: String)
}

/// A deletion-specific store seam. Persistence-only fakes do not need to
/// implement destructive behavior.
protocol CaptureDeletionStoring: AnyObject {
    var databaseURL: URL { get }

    func deleteCapture(
        _ captureID: CaptureID,
        validateStorage: () throws -> Void,
        disposeFiles: ([StoredCaptureAsset]) -> CaptureDeletionFileDisposition
    ) throws -> CaptureDeletionStoreOutcome
}

protocol CaptureItemRecycling {
    /// Moves an item to a recoverable location and returns that location when
    /// the platform exposes it.
    func recycleItem(at url: URL) throws -> URL?
}

/// A recycler can use this error when it performed a move but a later check
/// failed. The deletion coordinator still treats the operation as failed, but
/// can verify and report the recoverable destination.
struct CaptureItemRecycleError: LocalizedError, Sendable {
    let message: String
    let recycledURL: URL?

    init(message: String, recycledURL: URL? = nil) {
        self.message = message
        self.recycledURL = recycledURL
    }

    public var errorDescription: String? { message }
}

struct SystemTrashRecycler: CaptureItemRecycling {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func recycleItem(at url: URL) throws -> URL? {
        var resultingURL: NSURL?
        do {
            try fileManager.trashItem(at: url, resultingItemURL: &resultingURL)
        } catch {
            throw CaptureItemRecycleError(
                message: error.localizedDescription,
                recycledURL: resultingURL as URL?
            )
        }
        return resultingURL as URL?
    }
}

public struct CaptureDeletionResult: Equatable, Sendable {
    public let captureID: CaptureID
    public let movedItems: [CaptureRecycledItem]
    public let alreadyMissingURLs: [URL]
    public let removedRowCount: Int
    public let databaseReportedError: String?

    public init(
        captureID: CaptureID,
        movedItems: [CaptureRecycledItem],
        alreadyMissingURLs: [URL],
        removedRowCount: Int,
        databaseReportedError: String? = nil
    ) {
        self.captureID = captureID
        self.movedItems = movedItems
        self.alreadyMissingURLs = alreadyMissingURLs
        self.removedRowCount = removedRowCount
        self.databaseReportedError = databaseReportedError
    }
}

public enum CaptureDeletionFailureKind: Equatable, Sendable {
    case notIndexed
    case retryable
    case reconciliationRequired
}

public struct CaptureDeletionError: LocalizedError, Sendable {
    public let message: String
    public let movedItems: [CaptureRecycledItem]
    public let alreadyMissingURLs: [URL]
    public let failedPaths: [String]
    public let recoveryPaths: [String]
    public let removedRowCount: Int?
    public let requiresReconciliation: Bool
    public let kind: CaptureDeletionFailureKind

    public init(
        message: String,
        movedItems: [CaptureRecycledItem] = [],
        alreadyMissingURLs: [URL] = [],
        failedPaths: [String],
        recoveryPaths: [String],
        removedRowCount: Int? = nil,
        requiresReconciliation: Bool = false,
        kind: CaptureDeletionFailureKind = .retryable
    ) {
        self.message = message
        self.movedItems = movedItems
        self.alreadyMissingURLs = alreadyMissingURLs
        self.failedPaths = failedPaths
        self.recoveryPaths = recoveryPaths
        self.removedRowCount = removedRowCount
        self.requiresReconciliation = requiresReconciliation
        self.kind = kind
    }

    public var errorDescription: String? { message }
}

struct CaptureDeletionStorageValidationError: LocalizedError {
    let message: String
    let failedPaths: [String]

    var errorDescription: String? { message }
}

public final class CaptureDeletion {
    typealias StoreFactory = (
        URL,
        CaptureDatabaseAuthorization
    ) throws -> any CaptureDeletionStoring

    private struct Target {
        let storedPath: String
        let url: URL
        let parent: CaptureDirectoryAuthorization
        let identity: CaptureFileIdentity?
    }

    public let layout: CaptureStorageLayout
    private let fileOperations: any CaptureFileOperating
    private let recycler: any CaptureItemRecycling
    private let storeFactory: StoreFactory

    public init(
        layout: CaptureStorageLayout = .standard
    ) {
        self.layout = layout
        self.fileOperations = LocalCaptureFileOperations()
        self.recycler = SystemTrashRecycler()
        self.storeFactory = {
            try AssetStore(existingDatabaseURL: $0, authorization: $1)
        }
    }

    init(
        layout: CaptureStorageLayout = .standard,
        fileOperations: any CaptureFileOperating = LocalCaptureFileOperations(),
        recycler: any CaptureItemRecycling = SystemTrashRecycler(),
        storeFactory: @escaping StoreFactory = {
            try AssetStore(existingDatabaseURL: $0, authorization: $1)
        }
    ) {
        self.layout = layout
        self.fileOperations = fileOperations
        self.recycler = recycler
        self.storeFactory = storeFactory
    }

    /// Deletes only the authoritative SQLite graph for `captureID`. Callers
    /// cannot supply paths or an in-memory artifact bundle.
    public func delete(captureID: CaptureID) throws -> CaptureDeletionResult {
        let persistence = CapturePersistence(
            layout: layout,
            fileOperations: fileOperations
        )
        let authorization: CaptureStorageAuthorization
        do {
            authorization = try authorizeExistingStorage()
        } catch {
            let paths = existingStorageFailurePaths()
            throw CaptureDeletionError(
                message: error.localizedDescription,
                failedPaths: paths,
                recoveryPaths: paths,
                removedRowCount: 0,
                requiresReconciliation: false
            )
        }

        let store: any CaptureDeletionStoring
        do {
            store = try storeFactory(layout.databaseURL, authorization.databaseAuthorization)
        } catch {
            throw databaseFailure(error.localizedDescription, requiresReconciliation: false)
        }

        let outcome: CaptureDeletionStoreOutcome
        do {
            outcome = try store.deleteCapture(
                captureID,
                validateStorage: {
                    try self.validateStorage(
                        authorization,
                        persistence: persistence
                    )
                },
                disposeFiles: { rows in
                    self.dispose(
                        rows: rows,
                        authorization: authorization,
                        persistence: persistence
                    )
                }
            )
        } catch {
            throw databaseFailure(error.localizedDescription, requiresReconciliation: false)
        }

        switch outcome {
        case .notIndexed:
            throw CaptureDeletionError(
                message: "No indexed capture exists for \(captureID)",
                failedPaths: [],
                recoveryPaths: [],
                removedRowCount: 0,
                requiresReconciliation: false,
                kind: .notIndexed
            )
        case let .committed(rowCount, files):
            return result(
                captureID: captureID,
                rowCount: rowCount,
                files: files,
                reportedError: nil
            )
        case let .committedAfterReportedError(rowCount, files, detail):
            return result(
                captureID: captureID,
                rowCount: rowCount,
                files: files,
                reportedError: detail
            )
        case let .notCommitted(files, detail):
            throw deletionFailure(
                detail,
                files: files,
                requiresReconciliation: false
            )
        case let .reconciliationRequired(files, detail):
            throw deletionFailure(
                detail,
                files: files,
                requiresReconciliation: true
            )
        }
    }

    private func result(
        captureID: CaptureID,
        rowCount: Int,
        files: CaptureDeletionFileDisposition,
        reportedError: String?
    ) -> CaptureDeletionResult {
        CaptureDeletionResult(
            captureID: captureID,
            movedItems: files.movedItems,
            alreadyMissingURLs: files.alreadyMissingURLs,
            removedRowCount: rowCount,
            databaseReportedError: reportedError
        )
    }

    private func dispose(
        rows: [StoredCaptureAsset],
        authorization: CaptureStorageAuthorization,
        persistence: CapturePersistence
    ) -> CaptureDeletionFileDisposition {
        let planned = planTargets(
            rows: rows,
            authorization: authorization,
            persistence: persistence
        )
        guard planned.failures.isEmpty else {
            return CaptureDeletionFileDisposition(
                failures: planned.failures,
                storageAuthorizationChanged: planned.storageAuthorizationChanged
            )
        }

        var moved: [CaptureRecycledItem] = []
        var missing: [URL] = []
        var failures: [CaptureDeletionFileFailure] = []
        var completedStoredPaths: [String] = []
        var storageAuthorizationChanged = false
        for target in planned.targets {
            do {
                try persistence.revalidateStorageAuthorization(authorization)
            } catch {
                storageAuthorizationChanged = true
                failures.append(failure(target, error.localizedDescription))
                continue
            }
            do {
                let currentIdentity = try fileOperations.fileIdentity(at: target.url)
                if currentIdentity == nil {
                    missing.append(target.url)
                    completedStoredPaths.append(target.storedPath)
                    continue
                }
                guard currentIdentity == target.identity,
                      currentIdentity?.kind == .regularFile
                else {
                    failures.append(failure(target, "file identity changed after preflight"))
                    continue
                }
                let resolved = try fileOperations.resolvedURL(at: target.url)
                guard resolved.deletingLastPathComponent().path == target.parent.resolvedURL.path,
                      resolved.lastPathComponent == target.url.lastPathComponent
                else {
                    failures.append(failure(target, "file escaped its pinned parent"))
                    continue
                }

                var recycledURL: URL?
                var recycleError: Error?
                do {
                    recycledURL = try recycler.recycleItem(at: target.url)
                } catch {
                    recycleError = error
                    recycledURL = (error as? CaptureItemRecycleError)?.recycledURL
                }

                var authorizationError: Error?
                do {
                    try persistence.revalidateStorageAuthorization(authorization)
                } catch {
                    authorizationError = error
                    storageAuthorizationChanged = true
                }
                do {
                    if try fileOperations.fileIdentity(at: target.url) == nil {
                        guard let recycledURL else {
                            failures.append(failure(
                                target,
                                "original disappeared but the recycler returned no recovery location"
                            ))
                            continue
                        }
                        guard let recycledIdentity = try fileOperations.fileIdentity(at: recycledURL),
                              recycledIdentity == target.identity,
                              recycledIdentity.kind == .regularFile
                        else {
                            failures.append(failure(
                                target,
                                "recycler destination does not contain the preflight file identity",
                                recoveryURL: recycledURL
                            ))
                            continue
                        }
                        moved.append(CaptureRecycledItem(
                            originalURL: target.url,
                            recycledURL: recycledURL
                        ))
                        completedStoredPaths.append(target.storedPath)
                        if recycleError != nil || authorizationError != nil {
                            let details = [
                                recycleError.map {
                                    "recycler reported an error after the original disappeared: \($0.localizedDescription)"
                                },
                                authorizationError.map {
                                    "storage authorization changed: \($0.localizedDescription)"
                                },
                            ].compactMap { $0 }.joined(separator: "; ")
                            failures.append(failure(
                                target,
                                details,
                                recoveryURL: recycledURL
                            ))
                        }
                    } else {
                        let detail = recycleError.map {
                            "recycler reported an error and the original remains: \($0.localizedDescription)"
                        } ?? "recycler returned but the original remains"
                        failures.append(failure(target, detail, recoveryURL: recycledURL))
                    }
                } catch {
                    let authorizationDetail = authorizationError.map {
                        "; storage authorization also changed: \($0.localizedDescription)"
                    } ?? ""
                    failures.append(failure(
                        target,
                        "could not reconcile recycler result: \(error.localizedDescription)\(authorizationDetail)",
                        recoveryURL: recycledURL
                    ))
                }
            } catch {
                failures.append(failure(target, error.localizedDescription))
            }
        }
        return CaptureDeletionFileDisposition(
            movedItems: moved,
            alreadyMissingURLs: missing,
            failures: failures,
            completedStoredPaths: completedStoredPaths,
            storageAuthorizationChanged: storageAuthorizationChanged
        )
    }

    private func planTargets(
        rows: [StoredCaptureAsset],
        authorization: CaptureStorageAuthorization,
        persistence: CapturePersistence
    ) -> (
        targets: [Target],
        failures: [CaptureDeletionFileFailure],
        storageAuthorizationChanged: Bool
    ) {
        var targets: [Target] = []
        var failures: [CaptureDeletionFileFailure] = []
        var seenURLs = Set<URL>()
        var seenIdentities = Set<CaptureFileIdentity>()
        var storageAuthorizationChanged = false

        do {
            try persistence.revalidateStorageAuthorization(authorization)
        } catch {
            return (
                [],
                [CaptureDeletionFileFailure(
                    path: layout.hubRoot.path,
                    detail: error.localizedDescription
                )],
                true
            )
        }

        for row in rows {
            let parent: CaptureDirectoryAuthorization
            let directory: URL
            switch row.type {
            case "transcript":
                parent = authorization.transcriptsDirectory
                directory = layout.transcriptsDirectory
            case "audio":
                parent = authorization.audioDirectory
                directory = layout.audioDirectory
            default:
                failures.append(CaptureDeletionFileFailure(
                    path: row.path,
                    detail: "unsupported capture asset type"
                ))
                continue
            }

            let pathResult = exactTarget(row: row, directory: directory)
            guard case let .success(url) = pathResult else {
                if case let .failure(detail) = pathResult {
                    failures.append(CaptureDeletionFileFailure(path: row.path, detail: detail))
                }
                continue
            }
            guard seenURLs.insert(url.standardizedFileURL).inserted else {
                failures.append(CaptureDeletionFileFailure(
                    path: row.path,
                    detail: "capture rows resolve to the same filesystem target"
                ))
                continue
            }

            do {
                try persistence.revalidateStorageAuthorization(authorization)
                let identity = try fileOperations.fileIdentity(at: url)
                if let identity {
                    guard identity.kind == .regularFile else {
                        failures.append(CaptureDeletionFileFailure(
                            path: url.path,
                            detail: "target is not a regular non-symlink file"
                        ))
                        continue
                    }
                    let resolved = try fileOperations.resolvedURL(at: url)
                    guard resolved.deletingLastPathComponent().path == parent.resolvedURL.path,
                          resolved.lastPathComponent == url.lastPathComponent
                    else {
                        failures.append(CaptureDeletionFileFailure(
                            path: url.path,
                            detail: "target escapes its pinned parent"
                        ))
                        continue
                    }
                    guard seenIdentities.insert(identity).inserted else {
                        failures.append(CaptureDeletionFileFailure(
                            path: url.path,
                            detail: "distinct capture rows alias the same physical file"
                        ))
                        continue
                    }
                }
                targets.append(Target(
                    storedPath: row.path,
                    url: url,
                    parent: parent,
                    identity: identity
                ))
            } catch {
                storageAuthorizationChanged = true
                failures.append(CaptureDeletionFileFailure(
                    path: url.path,
                    detail: error.localizedDescription
                ))
            }
        }

        do {
            try persistence.revalidateStorageAuthorization(authorization)
        } catch {
            storageAuthorizationChanged = true
            failures.append(CaptureDeletionFileFailure(
                path: layout.hubRoot.path,
                detail: error.localizedDescription
            ))
        }
        return (targets, failures, storageAuthorizationChanged)
    }

    private enum TargetPathResult {
        case success(URL)
        case failure(String)
    }

    private func exactTarget(
        row: StoredCaptureAsset,
        directory: URL
    ) -> TargetPathResult {
        let storedPath = row.path
        guard !storedPath.isEmpty,
              !storedPath.hasPrefix("/"),
              !storedPath.contains("\\"),
              !storedPath.contains("\0"),
              !storedPath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }),
              storedPath.range(of: "^[A-Za-z]:", options: .regularExpression) == nil
        else {
            return .failure("stored path is absolute, empty, or uses an unsupported separator")
        }
        let components = storedPath.split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return .failure("stored path contains traversal, dot, or empty components")
        }

        let rootComponents = layout.hubRoot.standardizedFileURL.pathComponents
        let directoryComponents = directory.standardizedFileURL.pathComponents
        guard directoryComponents.count > rootComponents.count,
              Array(directoryComponents.prefix(rootComponents.count)) == rootComponents
        else {
            return .failure("configured asset directory is outside the hub root")
        }
        let expectedPrefix = directoryComponents.dropFirst(rootComponents.count)
        guard components.count == expectedPrefix.count + 1,
              Array(components.dropLast()) == Array(expectedPrefix),
              !components.last!.isEmpty
        else {
            return .failure("stored path is not one filename directly under its configured directory")
        }
        let url = directory.appendingPathComponent(components.last!, isDirectory: false)
        guard url.deletingLastPathComponent().standardizedFileURL
                == directory.standardizedFileURL
        else {
            return .failure("stored path aliases outside its configured directory")
        }
        let filename = components.last!
        if row.type == "transcript" {
            guard let captureID = row.captureID,
                  filename.range(
                    of: "^facetime-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}-\(captureID.description)\\.md$",
                    options: .regularExpression
                  ) != nil
            else {
                return .failure("transcript filename is not bound to the capture UUID")
            }
        } else {
            guard let captureID = row.captureID,
                  let role = row.role,
                  filename.range(
                    of: "^facetime-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}-\(captureID.description)-\(role.rawValue)\\.wav$",
                    options: .regularExpression
                  ) != nil
            else {
                return .failure("audio filename is not bound to the capture UUID and role")
            }
        }
        return .success(url.standardizedFileURL)
    }

    private func authorizeExistingStorage() throws -> CaptureStorageAuthorization {
        guard let rootIdentity = try fileOperations.fileIdentity(at: layout.hubRoot),
              rootIdentity.kind == .directory
        else {
            throw CapturePersistenceError(
                message: "Capture hub root is not an existing real directory: \(layout.hubRoot.path)",
                residualURLs: []
            )
        }
        let rootResolved = try fileOperations.resolvedURL(at: layout.hubRoot)
        let root = CaptureDirectoryAuthorization(
            url: layout.hubRoot,
            resolvedURL: rootResolved,
            identity: rootIdentity
        )
        let transcripts = try authorizeExistingDirectory(
            layout.transcriptsDirectory,
            root: root
        )
        let audio = try authorizeExistingDirectory(layout.audioDirectory, root: root)
        let databaseParent = try authorizeExistingDirectory(
            layout.databaseURL.deletingLastPathComponent(),
            root: root
        )
        guard let databaseIdentity = try fileOperations.fileIdentity(at: layout.databaseURL),
              databaseIdentity.kind == .regularFile,
              try fileOperations.resolvedURL(at: layout.databaseURL).deletingLastPathComponent().path
                == databaseParent.resolvedURL.path
        else {
            throw CapturePersistenceError(
                message: "Capture database is not an existing regular file under its pinned parent: \(layout.databaseURL.path)",
                residualURLs: []
            )
        }
        return CaptureStorageAuthorization(
            hubRoot: root,
            transcriptsDirectory: transcripts,
            audioDirectory: audio,
            databaseParent: databaseParent,
            databaseURL: layout.databaseURL
        )
    }

    private func existingStorageFailurePaths() -> [String] {
        var paths: [String] = []
        for url in [
            layout.hubRoot,
            layout.transcriptsDirectory,
            layout.audioDirectory,
            layout.databaseURL.deletingLastPathComponent(),
        ] {
            do {
                if try fileOperations.itemKind(at: url) != .directory {
                    paths.append(url.path)
                }
            } catch {
                paths.append(url.path)
            }
        }
        do {
            if try fileOperations.itemKind(at: layout.databaseURL) != .regularFile {
                paths.append(layout.databaseURL.path)
            }
        } catch {
            paths.append(layout.databaseURL.path)
        }
        return uniquePaths(paths.isEmpty ? [layout.hubRoot.path] : paths)
    }

    private func validateStorage(
        _ authorization: CaptureStorageAuthorization,
        persistence: CapturePersistence
    ) throws {
        do {
            try persistence.revalidateStorageAuthorization(authorization)
        } catch {
            var failedPaths: [String] = []
            for directory in [
                authorization.hubRoot,
                authorization.transcriptsDirectory,
                authorization.audioDirectory,
                authorization.databaseParent,
            ] {
                do {
                    let identity = try fileOperations.fileIdentity(at: directory.url)
                    let resolved = try fileOperations.resolvedURL(at: directory.url)
                    if identity != directory.identity || resolved != directory.resolvedURL {
                        failedPaths.append(directory.url.path)
                    }
                } catch {
                    failedPaths.append(directory.url.path)
                }
            }
            do {
                if try fileOperations.itemKind(at: layout.databaseURL) != .regularFile {
                    failedPaths.append(layout.databaseURL.path)
                }
            } catch {
                failedPaths.append(layout.databaseURL.path)
            }
            if failedPaths.isEmpty { failedPaths = [layout.hubRoot.path] }
            throw CaptureDeletionStorageValidationError(
                message: error.localizedDescription,
                failedPaths: uniquePaths(failedPaths)
            )
        }
    }

    private func authorizeExistingDirectory(
        _ directory: URL,
        root: CaptureDirectoryAuthorization
    ) throws -> CaptureDirectoryAuthorization {
        let rootComponents = root.url.standardizedFileURL.pathComponents
        let targetComponents = directory.standardizedFileURL.pathComponents
        guard targetComponents.count >= rootComponents.count,
              Array(targetComponents.prefix(rootComponents.count)) == rootComponents
        else {
            throw CapturePersistenceError(
                message: "Capture storage directory escapes the configured root: \(directory.path)",
                residualURLs: []
            )
        }
        var current = root.url
        for component in targetComponents.dropFirst(rootComponents.count) {
            guard !component.isEmpty, component != ".", component != "..", component != "/" else {
                throw CapturePersistenceError(
                    message: "Capture storage directory contains traversal: \(directory.path)",
                    residualURLs: []
                )
            }
            current.appendPathComponent(component, isDirectory: true)
            guard try fileOperations.itemKind(at: current) == .directory else {
                throw CapturePersistenceError(
                    message: "Capture storage component is not a real directory: \(current.path)",
                    residualURLs: []
                )
            }
            let resolved = try fileOperations.resolvedURL(at: current)
            guard isInside(resolved.path, root: root.resolvedURL.path) else {
                throw CapturePersistenceError(
                    message: "Capture storage component resolves outside the hub root: \(current.path)",
                    residualURLs: []
                )
            }
        }
        guard let identity = try fileOperations.fileIdentity(at: directory),
              identity.kind == .directory
        else {
            throw CapturePersistenceError(
                message: "Capture storage directory is missing or unsafe: \(directory.path)",
                residualURLs: []
            )
        }
        return CaptureDirectoryAuthorization(
            url: directory,
            resolvedURL: try fileOperations.resolvedURL(at: directory),
            identity: identity
        )
    }

    private func isInside(_ candidate: String, root: String) -> Bool {
        candidate == root || candidate.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private func failure(
        _ target: Target,
        _ detail: String,
        recoveryURL: URL? = nil
    ) -> CaptureDeletionFileFailure {
        CaptureDeletionFileFailure(
            path: target.url.path,
            detail: detail,
            recoveryURL: recoveryURL
        )
    }

    private func deletionFailure(
        _ detail: String,
        files: CaptureDeletionFileDisposition,
        requiresReconciliation: Bool
    ) -> CaptureDeletionError {
        let reconciliationRequired = requiresReconciliation
            || files.storageAuthorizationChanged
        let databasePath = layout.databaseURL.path
        let fileFailures = files.failures.map(\.path)
        let failedPaths = fileFailures.isEmpty ? [databasePath] : fileFailures
        let recoveryPaths = uniquePaths(
            [databasePath]
                + fileFailures
                + files.movedItems.compactMap { $0.recycledURL?.path }
                + files.failures.compactMap { $0.recoveryURL?.path }
        )
        return CaptureDeletionError(
            message: detail,
            movedItems: files.movedItems,
            alreadyMissingURLs: files.alreadyMissingURLs,
            failedPaths: failedPaths,
            recoveryPaths: recoveryPaths,
            removedRowCount: reconciliationRequired ? nil : 0,
            requiresReconciliation: reconciliationRequired,
            kind: reconciliationRequired ? .reconciliationRequired : .retryable
        )
    }

    private func databaseFailure(
        _ detail: String,
        requiresReconciliation: Bool
    ) -> CaptureDeletionError {
        CaptureDeletionError(
            message: detail,
            failedPaths: [layout.databaseURL.path],
            recoveryPaths: [layout.databaseURL.path],
            removedRowCount: requiresReconciliation ? nil : 0,
            requiresReconciliation: requiresReconciliation,
            kind: requiresReconciliation ? .reconciliationRequired : .retryable
        )
    }

    private func uniquePaths(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }
}
