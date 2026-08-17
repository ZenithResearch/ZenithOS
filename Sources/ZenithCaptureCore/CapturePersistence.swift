import Foundation

public final class CapturePersistence {
    public typealias StoreFactory = (
        URL,
        CaptureDatabaseAuthorization
    ) throws -> any CaptureAssetStoring

    private struct PublishedMove {
        let staging: URL
        let final: URL
        let expectedIdentity: CaptureFileIdentity
        let parent: CaptureDirectoryAuthorization
    }

    public let layout: CaptureStorageLayout
    private let fileOperations: any CaptureFileOperating
    private let storeFactory: StoreFactory
    private let quarantineIDFactory: () -> UUID
    private static let maximumCaptureSeconds: Double = 7 * 24 * 60 * 60

    public init(
        layout: CaptureStorageLayout = .standard,
        fileOperations: any CaptureFileOperating = LocalCaptureFileOperations(),
        quarantineIDFactory: @escaping () -> UUID = UUID.init,
        storeFactory: @escaping StoreFactory = {
            try AssetStore(databaseURL: $0, authorization: $1)
        }
    ) {
        self.layout = layout
        self.fileOperations = fileOperations
        self.quarantineIDFactory = quarantineIDFactory
        self.storeFactory = storeFactory
    }

    /// Create and pin storage parents before an audio recorder opens its
    /// staging files. Callers revalidate the returned authorization immediately
    /// before each recorder; observed directory replacements fail closed.
    public func prepareForRecording(
        captureID: CaptureID,
        callDate: Date,
        destinations: [CaptureAudioDestination]
    ) throws -> CaptureStorageAuthorization {
        guard callDate.timeIntervalSinceReferenceDate.isFinite,
              destinations.count == CaptureAudioRole.allCases.count,
              Set(destinations.map(\.role)) == Set(CaptureAudioRole.allCases),
              destinations.allSatisfy({ destination in
                  destination == layout.audioDestination(
                      captureID: captureID,
                      callDate: callDate,
                      role: destination.role
                  )
              })
        else {
            throw CapturePersistenceError(
                message: "Recording destinations must be the exact you/remote UUID paths",
                residualURLs: []
            )
        }
        let authorization = try prepareStorage()
        for destination in destinations {
            try revalidateStorageAuthorization(authorization)
            guard try fileOperations.itemKind(at: destination.stagingURL) == .missing,
                  try fileOperations.itemKind(at: destination.finalURL) == .missing
            else {
                throw pathError("Recording destination already exists", destination.stagingURL)
            }
            let resolvedParent = try fileOperations.resolvedURL(
                at: destination.stagingURL.deletingLastPathComponent()
            )
            guard resolvedParent.path == authorization.audioDirectory.resolvedURL.path else {
                throw pathError("Recording destination escapes the exact audio directory", destination.stagingURL)
            }
        }
        try revalidateStorageAuthorization(authorization)
        return authorization
    }

    public func prepareStorage() throws -> CaptureStorageAuthorization {
        try prepareSafeStorageDirectories()
    }

    public func revalidateStorageAuthorization(
        _ authorization: CaptureStorageAuthorization
    ) throws {
        try validateStorageAuthorization(authorization)
    }

    public func captureAudioOwnership(
        at url: URL,
        storageAuthorization authorization: CaptureStorageAuthorization
    ) throws -> CaptureAudioOwnership {
        try revalidateStorageAuthorization(authorization)
        guard url.deletingLastPathComponent().standardizedFileURL
                == layout.audioDirectory,
              let identity = try fileOperations.fileIdentity(at: url),
              identity.kind == .regularFile
        else {
            throw pathError("Recorder output is not a regular file in the audio directory", url)
        }
        let resolved = try fileOperations.resolvedURL(at: url)
        guard resolved.deletingLastPathComponent().path
                == authorization.audioDirectory.resolvedURL.path
        else {
            throw pathError("Recorder output escaped its pinned audio parent", url)
        }
        try revalidateStorageAuthorization(authorization)
        return CaptureAudioOwnership(
            url: url.standardizedFileURL,
            identity: identity,
            parent: authorization.audioDirectory
        )
    }

    public func discardCapturedAudio(
        ownerships: [CaptureAudioOwnership],
        unownedURLs: [URL],
        storageAuthorization authorization: CaptureStorageAuthorization?
    ) -> CaptureCleanupResult {
        guard let authorization else {
            return CaptureCleanupResult(
                residualURLs: unique(unownedURLs + ownerships.map(\.url))
            )
        }
        do {
            try revalidateStorageAuthorization(authorization)
        } catch {
            return CaptureCleanupResult(
                residualURLs: unique(unownedURLs + ownerships.map(\.url))
            )
        }

        var residuals: [URL] = []
        for url in unownedURLs {
            do {
                try revalidateStorageAuthorization(authorization)
                if itemIsPresent(url) { residuals.append(url) }
                try revalidateStorageAuthorization(authorization)
            } catch {
                residuals.append(url)
            }
        }

        for ownership in ownerships {
            var attemptedQuarantine: URL?
            do {
                try discardOwnedAudio(
                    ownership,
                    authorization: authorization,
                    attemptedQuarantine: &attemptedQuarantine
                )
            } catch {
                let candidates = [ownership.url, attemptedQuarantine].compactMap { $0 }
                let present = candidates.filter(itemIsPresent)
                residuals.append(contentsOf: present.isEmpty
                    ? [attemptedQuarantine ?? ownership.url]
                    : present)
            }
        }
        return CaptureCleanupResult(residualURLs: unique(residuals))
    }

    @discardableResult
    public func persist(
        captureID: CaptureID,
        segments: [TranscriptSegment],
        audioFiles: [CapturedAudioFile],
        callDate: Date,
        remoteLabel: String,
        storageAuthorization suppliedAuthorization: CaptureStorageAuthorization? = nil
    ) throws -> CaptureArtifactBundle {
        // Validate all untrusted numeric/role input before any filesystem call,
        // including directory creation or lstat/realpath inspection.
        try validateInputs(
            captureID: captureID,
            segments: segments,
            audioFiles: audioFiles,
            callDate: callDate
        )

        let authorization: CaptureStorageAuthorization
        if let suppliedAuthorization {
            try revalidateStorageAuthorization(suppliedAuthorization)
            authorization = suppliedAuthorization
        } else {
            authorization = try prepareStorage()
        }
        try revalidateStorageAuthorization(authorization)
        let transcript = layout.transcriptURLs(captureID: captureID, callDate: callDate)
        let audioIdentities: [URL: CaptureFileIdentity]
        do {
            audioIdentities = try validateArtifactLeaves(
                audioFiles: audioFiles,
                transcript: transcript,
                authorization: authorization
            )
        } catch {
            throw classifyFailure(
                error,
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: [],
                includeDatabase: false
            )
        }

        let transcriptPath = try layout.relativePath(for: transcript.final)
        let audioPaths = try audioFiles.map {
            try layout.relativePath(for: $0.destination.finalURL)
        }
        let markdown = renderMarkdown(
            segments: segments,
            audioFiles: audioFiles,
            audioPaths: audioPaths,
            callDate: callDate,
            remoteLabel: remoteLabel
        )
        do {
            try revalidateStorageAuthorization(authorization)
            try fileOperations.write(Data(markdown.utf8), to: transcript.staging)
            try revalidateStorageAuthorization(authorization)
        } catch {
            throw classifyFailure(
                error,
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: [],
                includeDatabase: false
            )
        }
        guard let transcriptIdentity = try fileOperations.fileIdentity(at: transcript.staging),
              transcriptIdentity.kind == .regularFile
        else {
            throw classifyFailure(
                pathError("Transcript staging write did not create a regular file", transcript.staging),
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: [],
                includeDatabase: false
            )
        }

        let draft = CaptureRegistrationDraft(
            captureID: captureID,
            transcriptPath: transcriptPath,
            createdAt: ISO8601DateFormatter().string(from: callDate),
            audio: zip(audioFiles, audioPaths).map { audio, path in
                CaptureAudioRegistrationDraft(
                    path: path,
                    role: audio.destination.role,
                    duration: audio.duration
                )
            }
        )

        let databaseExisted = (try? fileOperations.itemKind(at: layout.databaseURL))
            != .missing
        let store: any CaptureAssetStoring
        do {
            try revalidateStorageAuthorization(authorization)
            store = try storeFactory(
                layout.databaseURL,
                authorization.databaseAuthorization
            )
            try revalidateStorageAuthorization(authorization)
            guard try fileOperations.itemKind(at: layout.databaseURL) == .regularFile else {
                throw CapturePersistenceError(
                    message: "Capture database is not a regular non-symlink file",
                    residualURLs: [layout.databaseURL]
                )
            }
        } catch {
            try? removeOwnedRegularFile(
                transcript.staging,
                expectedIdentity: transcriptIdentity,
                parent: authorization.transcriptsDirectory,
                authorization: authorization
            )
            throw classifyFailure(
                error,
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: [],
                includeDatabase: !databaseExisted && itemIsPresent(layout.databaseURL)
            )
        }

        var publishedMoves: [PublishedMove] = []
        let outcome: CaptureRegistrationOutcome
        do {
            outcome = try store.registerCapture(draft) {
                for audio in audioFiles {
                    try self.revalidateStorageAuthorization(authorization)
                    try requireStableStagingFile(
                        audio.destination.stagingURL,
                        expectedIdentity: audioIdentities[audio.destination.stagingURL]!,
                        exactParent: authorization.audioDirectory,
                        authorization: authorization
                    )
                    guard try fileOperations.itemKind(at: audio.destination.finalURL) == .missing else {
                        throw pathError(
                            "Final audio appeared after storage preflight",
                            audio.destination.finalURL
                        )
                    }
                    let move = PublishedMove(
                        staging: audio.destination.stagingURL,
                        final: audio.destination.finalURL,
                        expectedIdentity: audioIdentities[audio.destination.stagingURL]!,
                        parent: authorization.audioDirectory
                    )
                    publishedMoves.append(move)
                    try fileOperations.moveItem(
                        at: audio.destination.stagingURL,
                        to: audio.destination.finalURL
                    )
                    try verifyPublishedMove(move, authorization: authorization)
                }
                try self.revalidateStorageAuthorization(authorization)
                try requireStableStagingFile(
                    transcript.staging,
                    expectedIdentity: transcriptIdentity,
                    exactParent: authorization.transcriptsDirectory,
                    authorization: authorization
                )
                guard try fileOperations.itemKind(at: transcript.final) == .missing else {
                    throw pathError(
                        "Final transcript appeared after storage preflight",
                        transcript.final
                    )
                }
                let transcriptMove = PublishedMove(
                    staging: transcript.staging,
                    final: transcript.final,
                    expectedIdentity: transcriptIdentity,
                    parent: authorization.transcriptsDirectory
                )
                publishedMoves.append(transcriptMove)
                try fileOperations.moveItem(at: transcript.staging, to: transcript.final)
                try verifyPublishedMove(transcriptMove, authorization: authorization)
            }
        } catch {
            compensate(
                publishedMoves: publishedMoves,
                transcriptStaging: transcript.staging,
                transcriptIdentity: transcriptIdentity,
                authorization: authorization
            )
            throw classifyFailure(
                error,
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: Set(publishedMoves.map(\.final)),
                includeDatabase: true
            )
        }

        switch outcome {
        case let .committed(registration):
            return try finishCommitted(
                registration,
                reportedError: nil,
                captureID: captureID,
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedMoves: publishedMoves,
                authorization: authorization
            )
        case let .committedAfterReportedError(registration, detail):
            return try finishCommitted(
                registration,
                reportedError: detail,
                captureID: captureID,
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedMoves: publishedMoves,
                authorization: authorization
            )
        case let .notCommitted(detail):
            compensate(
                publishedMoves: publishedMoves,
                transcriptStaging: transcript.staging,
                transcriptIdentity: transcriptIdentity,
                authorization: authorization
            )
            let includeDatabase = !storageAuthorizationIsValid(authorization)
            throw classifyFailure(
                CapturePersistenceError(message: detail, residualURLs: []),
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: Set(publishedMoves.map(\.final)),
                includeDatabase: includeDatabase
            )
        case let .indeterminate(_, detail):
            // Unknown/mixed database state must preserve all evidence. Never
            // move or remove a file until an operator reconciles the exact rows.
            throw classifyFailure(
                CapturePersistenceError(message: detail, residualURLs: []),
                audioFiles: audioFiles,
                transcriptURLs: transcript,
                publishedFinalURLs: Set(publishedMoves.map(\.final)),
                includeDatabase: true
            )
        }
    }

    private func validateInputs(
        captureID: CaptureID,
        segments: [TranscriptSegment],
        audioFiles: [CapturedAudioFile],
        callDate: Date
    ) throws {
        guard callDate.timeIntervalSinceReferenceDate.isFinite else {
            throw CapturePersistenceError(message: "Capture date must be finite", residualURLs: [])
        }
        guard audioFiles.count == CaptureAudioRole.allCases.count,
              Set(audioFiles.map(\.destination.role)) == Set(CaptureAudioRole.allCases)
        else {
            throw CapturePersistenceError(
                message: "Capture must contain exactly one you and one remote audio source",
                residualURLs: []
            )
        }
        for audio in audioFiles {
            guard audio.duration.isFinite,
                  audio.duration >= 0,
                  audio.duration <= Self.maximumCaptureSeconds
            else {
                throw CapturePersistenceError(
                    message: "Audio duration must be finite and between 0 and one week",
                    residualURLs: []
                )
            }
            let expected = layout.audioDestination(
                captureID: captureID,
                callDate: callDate,
                role: audio.destination.role
            )
            guard audio.destination == expected else {
                throw CapturePersistenceError(
                    message: "Capture audio destination does not match its UUID and role",
                    residualURLs: []
                )
            }
            guard let ownership = audio.ownership,
                  ownership.url.standardizedFileURL
                    == audio.destination.stagingURL.standardizedFileURL,
                  ownership.parent.url.standardizedFileURL == layout.audioDirectory
            else {
                throw CapturePersistenceError(
                    message: "Capture audio is missing recorder-created file ownership",
                    residualURLs: []
                )
            }
        }
        guard segments.allSatisfy({
            $0.timestamp.isFinite
                && $0.timestamp >= 0
                && $0.timestamp <= Self.maximumCaptureSeconds
        }) else {
            throw CapturePersistenceError(
                message: "Transcript timestamps must be finite and between 0 and one week",
                residualURLs: []
            )
        }
    }

    private func prepareSafeStorageDirectories() throws -> CaptureStorageAuthorization {
        let hubKind = try fileOperations.itemKind(at: layout.hubRoot)
        switch hubKind {
        case .missing:
            try fileOperations.createDirectory(at: layout.hubRoot)
        case .directory:
            break
        case .symbolicLink:
            throw pathError("Configured hub root must not be a symbolic link", layout.hubRoot)
        case .regularFile, .other:
            throw pathError("Configured hub root must be a directory", layout.hubRoot)
        }
        guard try fileOperations.itemKind(at: layout.hubRoot) == .directory else {
            throw pathError("Configured hub root could not be created safely", layout.hubRoot)
        }
        let hubAuthorization = try pinDirectory(layout.hubRoot)

        for directory in [
            layout.transcriptsDirectory,
            layout.audioDirectory,
            layout.databaseURL.deletingLastPathComponent(),
        ] {
            try ensureSafeDirectory(
                directory,
                lexicalRoot: layout.hubRoot,
                resolvedRoot: hubAuthorization.resolvedURL
            )
        }
        let databaseKind = try fileOperations.itemKind(at: layout.databaseURL)
        guard databaseKind == .missing || databaseKind == .regularFile else {
            throw pathError(
                "Capture database must be missing or a regular non-symlink file",
                layout.databaseURL
            )
        }
        let authorization = CaptureStorageAuthorization(
            hubRoot: hubAuthorization,
            transcriptsDirectory: try pinDirectory(layout.transcriptsDirectory),
            audioDirectory: try pinDirectory(layout.audioDirectory),
            databaseParent: try pinDirectory(
                layout.databaseURL.deletingLastPathComponent()
            ),
            databaseURL: layout.databaseURL
        )
        try validateStorageAuthorization(authorization)
        return authorization
    }

    private func pinDirectory(_ url: URL) throws -> CaptureDirectoryAuthorization {
        guard let identity = try fileOperations.fileIdentity(at: url),
              identity.kind == .directory
        else {
            throw pathError("Storage authorization requires a real directory", url)
        }
        return CaptureDirectoryAuthorization(
            url: url.standardizedFileURL,
            resolvedURL: try fileOperations.resolvedURL(at: url),
            identity: identity
        )
    }

    private func validateStorageAuthorization(
        _ authorization: CaptureStorageAuthorization
    ) throws {
        guard authorization.hubRoot.url.standardizedFileURL == layout.hubRoot,
              authorization.transcriptsDirectory.url.standardizedFileURL
                == layout.transcriptsDirectory,
              authorization.audioDirectory.url.standardizedFileURL == layout.audioDirectory,
              authorization.databaseParent.url.standardizedFileURL
                == layout.databaseURL.deletingLastPathComponent(),
              authorization.databaseURL.standardizedFileURL == layout.databaseURL
        else {
            throw CapturePersistenceError(
                message: "Storage authorization does not match the configured layout",
                residualURLs: []
            )
        }

        let currentRoot = try validatePinnedDirectory(authorization.hubRoot)
        let currentTranscripts = try validatePinnedDirectory(
            authorization.transcriptsDirectory
        )
        let currentAudio = try validatePinnedDirectory(authorization.audioDirectory)
        let currentDatabaseParent = try validatePinnedDirectory(
            authorization.databaseParent
        )
        for (url, resolved) in [
            (authorization.transcriptsDirectory.url, currentTranscripts),
            (authorization.audioDirectory.url, currentAudio),
            (authorization.databaseParent.url, currentDatabaseParent),
        ] where !isInsidePath(resolved.path, root: currentRoot.path, allowEqual: true) {
            throw pathError("Pinned storage directory escaped the hub root", url)
        }

        let databaseKind = try fileOperations.itemKind(at: layout.databaseURL)
        guard databaseKind == .missing || databaseKind == .regularFile else {
            throw pathError(
                "Capture database must be missing or a regular non-symlink file",
                layout.databaseURL
            )
        }
    }

    private func validatePinnedDirectory(
        _ authorization: CaptureDirectoryAuthorization
    ) throws -> URL {
        guard let identity = try fileOperations.fileIdentity(at: authorization.url),
              identity == authorization.identity,
              identity.kind == .directory
        else {
            throw pathError("Pinned storage directory identity changed", authorization.url)
        }
        let resolved = try fileOperations.resolvedURL(at: authorization.url)
        guard resolved.path == authorization.resolvedURL.path else {
            throw pathError("Pinned storage directory resolved path changed", authorization.url)
        }
        return resolved
    }

    private func ensureSafeDirectory(
        _ directory: URL,
        lexicalRoot: URL,
        resolvedRoot: URL
    ) throws {
        let rootComponents = lexicalRoot.standardizedFileURL.pathComponents
        let targetComponents = directory.standardizedFileURL.pathComponents
        guard targetComponents.count >= rootComponents.count,
              Array(targetComponents.prefix(rootComponents.count)) == rootComponents
        else {
            throw pathError("Storage directory escapes the configured hub root", directory)
        }

        var current = lexicalRoot.standardizedFileURL
        for component in targetComponents.dropFirst(rootComponents.count) {
            guard component != ".", component != "..", component != "/" else {
                throw pathError("Storage directory contains traversal", directory)
            }
            current.appendPathComponent(component, isDirectory: true)
            switch try fileOperations.itemKind(at: current) {
            case .missing:
                try fileOperations.createDirectory(at: current)
            case .directory:
                break
            case .symbolicLink:
                throw pathError("Storage path contains a symbolic-link component", current)
            case .regularFile, .other:
                throw pathError("Storage path component is not a directory", current)
            }
            guard try fileOperations.itemKind(at: current) == .directory else {
                throw pathError("Storage directory creation was not stable", current)
            }
            let resolved = try fileOperations.resolvedURL(at: current)
            guard isInsidePath(
                resolved.path,
                root: resolvedRoot.path,
                allowEqual: true
            ) else {
                throw pathError("Resolved storage directory escapes the hub root", current)
            }
        }
    }

    private func validateArtifactLeaves(
        audioFiles: [CapturedAudioFile],
        transcript: (staging: URL, final: URL),
        authorization: CaptureStorageAuthorization
    ) throws -> [URL: CaptureFileIdentity] {
        var identities: [URL: CaptureFileIdentity] = [:]
        for audio in audioFiles {
            try revalidateStorageAuthorization(authorization)
            guard let ownership = audio.ownership,
                  ownership.parent == authorization.audioDirectory
            else {
                throw pathError(
                    "Recorder ownership does not match the active audio-directory pin",
                    audio.destination.stagingURL
                )
            }
            guard let identity = try fileOperations.fileIdentity(
                at: audio.destination.stagingURL
            ), identity == ownership.identity,
               identity.kind == .regularFile
            else {
                throw pathError(
                    "Staged audio no longer matches its recorder-created identity",
                    audio.destination.stagingURL
                )
            }
            guard try fileOperations.itemKind(at: audio.destination.finalURL) == .missing else {
                throw pathError(
                    "Final capture destination must not already exist",
                    audio.destination.finalURL
                )
            }
            let resolvedStage = try fileOperations.resolvedURL(at: audio.destination.stagingURL)
            guard resolvedStage.deletingLastPathComponent().path
                    == authorization.audioDirectory.resolvedURL.path
            else {
                throw pathError("Staged audio resolves outside the exact audio directory", resolvedStage)
            }
            identities[audio.destination.stagingURL] = ownership.identity
        }
        guard try fileOperations.itemKind(at: transcript.staging) == .missing,
              try fileOperations.itemKind(at: transcript.final) == .missing
        else {
            throw pathError("Transcript staging/final destination already exists", transcript.final)
        }
        try revalidateStorageAuthorization(authorization)
        return identities
    }

    private func requireStableStagingFile(
        _ url: URL,
        expectedIdentity: CaptureFileIdentity,
        exactParent: CaptureDirectoryAuthorization,
        authorization: CaptureStorageAuthorization
    ) throws {
        try revalidateStorageAuthorization(authorization)
        guard let currentIdentity = try fileOperations.fileIdentity(at: url),
              currentIdentity == expectedIdentity,
              currentIdentity.kind == .regularFile
        else {
            throw pathError("Staged artifact changed after validation", url)
        }
        let resolved = try fileOperations.resolvedURL(at: url)
        guard resolved.deletingLastPathComponent().path == exactParent.resolvedURL.path else {
            throw pathError("Staged artifact no longer resolves inside its exact parent", url)
        }
    }

    private func verifyPublishedMove(
        _ move: PublishedMove,
        authorization: CaptureStorageAuthorization
    ) throws {
        try revalidateStorageAuthorization(authorization)
        guard try fileOperations.itemKind(at: move.staging) == .missing,
              let finalIdentity = try fileOperations.fileIdentity(at: move.final),
              finalIdentity == move.expectedIdentity,
              finalIdentity.kind == .regularFile
        else {
            throw pathError("Published artifact identity differs from its staged file", move.final)
        }
        let resolved = try fileOperations.resolvedURL(at: move.final)
        guard resolved.deletingLastPathComponent().path == move.parent.resolvedURL.path else {
            throw pathError("Published artifact escaped its pinned parent", move.final)
        }
        try revalidateStorageAuthorization(authorization)
    }

    private func finishCommitted(
        _ registration: CaptureRegistration,
        reportedError: String?,
        captureID: CaptureID,
        audioFiles: [CapturedAudioFile],
        transcriptURLs: (staging: URL, final: URL),
        publishedMoves: [PublishedMove],
        authorization: CaptureStorageAuthorization
    ) throws -> CaptureArtifactBundle {
        do {
            let expectedFinalURLs = Set(
                audioFiles.map(\.destination.finalURL) + [transcriptURLs.final]
            )
            guard publishedMoves.count == expectedFinalURLs.count,
                  Set(publishedMoves.map(\.final)) == expectedFinalURLs
            else {
                throw CapturePersistenceError(
                    message: "Published move set is incomplete",
                    residualURLs: []
                )
            }
            for move in publishedMoves {
                try verifyPublishedMove(move, authorization: authorization)
            }
        } catch {
            let prefix = reportedError.map { "\($0); " } ?? ""
            throw classifyFailure(
                CapturePersistenceError(
                    message: prefix
                        + "database committed but final artifact state is incomplete: "
                        + error.localizedDescription,
                    residualURLs: []
                ),
                audioFiles: audioFiles,
                transcriptURLs: transcriptURLs,
                publishedFinalURLs: Set(publishedMoves.map(\.final)),
                includeDatabase: true
            )
        }
        let artifacts = zip(audioFiles, registration.audioAssetIDs).map { audio, assetID in
            CaptureAudioArtifact(
                assetID: assetID,
                url: audio.destination.finalURL,
                role: audio.destination.role,
                duration: audio.duration
            )
        }
        return CaptureArtifactBundle(
            captureID: captureID,
            transcriptAssetID: registration.transcriptAssetID,
            transcriptURL: transcriptURLs.final,
            audio: artifacts,
            databaseURL: layout.databaseURL
        )
    }

    private func discardOwnedAudio(
        _ ownership: CaptureAudioOwnership,
        authorization: CaptureStorageAuthorization,
        attemptedQuarantine: inout URL?
    ) throws {
        try revalidateStorageAuthorization(authorization)
        guard ownership.url.deletingLastPathComponent().standardizedFileURL
                == layout.audioDirectory,
              ownership.parent == authorization.audioDirectory
        else {
            throw pathError("Audio cleanup ownership does not match the pinned layout", ownership.url)
        }
        if try fileOperations.itemKind(at: ownership.url) == .missing {
            try revalidateStorageAuthorization(authorization)
            return
        }
        try requireOwnedAudioFile(
            at: ownership.url,
            ownership: ownership,
            authorization: authorization
        )

        let quarantine = try makeQuarantineURL(for: ownership.url)
        attemptedQuarantine = quarantine
        try revalidateStorageAuthorization(authorization)
        try requireOwnedAudioFile(
            at: ownership.url,
            ownership: ownership,
            authorization: authorization
        )
        guard try fileOperations.itemKind(at: quarantine) == .missing else {
            throw pathError("Audio cleanup quarantine path is not unique", quarantine)
        }

        var reportedMoveError: Error?
        do {
            try fileOperations.moveItem(at: ownership.url, to: quarantine)
        } catch {
            reportedMoveError = error
        }
        do {
            try revalidateStorageAuthorization(authorization)
            guard try fileOperations.itemKind(at: ownership.url) == .missing else {
                throw pathError("Owned audio remained after quarantine move", ownership.url)
            }
            try requireOwnedAudioFile(
                at: quarantine,
                ownership: ownership,
                authorization: authorization
            )
        } catch {
            if let reportedMoveError {
                throw CapturePersistenceError(
                    message: "Audio quarantine move reported \(reportedMoveError.localizedDescription); "
                        + error.localizedDescription,
                    residualURLs: []
                )
            }
            throw error
        }

        // The last check before deletion repeats the identity and parent proof;
        // a raced replacement is evidence, not something cleanup may unlink.
        try requireOwnedAudioFile(
            at: quarantine,
            ownership: ownership,
            authorization: authorization
        )
        var reportedRemoveError: Error?
        do {
            try fileOperations.removeItem(at: quarantine)
        } catch {
            reportedRemoveError = error
        }
        do {
            try revalidateStorageAuthorization(authorization)
            guard try fileOperations.itemKind(at: quarantine) == .missing,
                  try fileOperations.itemKind(at: ownership.url) == .missing
            else {
                throw pathError("Owned audio cleanup did not remain deleted", quarantine)
            }
        } catch {
            if let reportedRemoveError {
                throw CapturePersistenceError(
                    message: "Audio quarantine removal reported "
                        + "\(reportedRemoveError.localizedDescription); "
                        + error.localizedDescription,
                    residualURLs: []
                )
            }
            throw error
        }
    }

    private func requireOwnedAudioFile(
        at url: URL,
        ownership: CaptureAudioOwnership,
        authorization: CaptureStorageAuthorization
    ) throws {
        try revalidateStorageAuthorization(authorization)
        guard let identity = try fileOperations.fileIdentity(at: url),
              identity == ownership.identity,
              identity.kind == .regularFile
        else {
            throw pathError("Audio cleanup candidate identity is not recorder-owned", url)
        }
        let resolved = try fileOperations.resolvedURL(at: url)
        guard resolved.deletingLastPathComponent().path
                == ownership.parent.resolvedURL.path
        else {
            throw pathError("Audio cleanup candidate escaped its pinned parent", url)
        }
    }

    private func makeQuarantineURL(for url: URL) throws -> URL {
        for _ in 0 ..< 16 {
            let token = quarantineIDFactory().uuidString.lowercased()
            let candidate = url.deletingLastPathComponent().appendingPathComponent(
                ".\(url.lastPathComponent).discard-\(token).quarantine"
            )
            if try fileOperations.itemKind(at: candidate) == .missing {
                return candidate
            }
        }
        throw pathError("Could not allocate a unique audio cleanup quarantine", url)
    }

    private func compensate(
        publishedMoves: [PublishedMove],
        transcriptStaging: URL,
        transcriptIdentity: CaptureFileIdentity,
        authorization: CaptureStorageAuthorization
    ) {
        for move in publishedMoves.reversed() {
            try? compensateOwnedMove(move, authorization: authorization)
        }
        try? removeOwnedRegularFile(
            transcriptStaging,
            expectedIdentity: transcriptIdentity,
            parent: authorization.transcriptsDirectory,
            authorization: authorization
        )
    }

    private func compensateOwnedMove(
        _ move: PublishedMove,
        authorization: CaptureStorageAuthorization
    ) throws {
        try revalidateStorageAuthorization(authorization)
        guard let finalIdentity = try fileOperations.fileIdentity(at: move.final),
              finalIdentity == move.expectedIdentity,
              finalIdentity.kind == .regularFile,
              try fileOperations.itemKind(at: move.staging) == .missing
        else { return }
        let resolvedFinal = try fileOperations.resolvedURL(at: move.final)
        guard resolvedFinal.deletingLastPathComponent().path == move.parent.resolvedURL.path else {
            return
        }
        try fileOperations.moveItem(at: move.final, to: move.staging)
        try revalidateStorageAuthorization(authorization)
        guard let restoredIdentity = try fileOperations.fileIdentity(at: move.staging),
              restoredIdentity == move.expectedIdentity,
              try fileOperations.itemKind(at: move.final) == .missing
        else {
            throw pathError("Compensated artifact identity is incomplete", move.staging)
        }
        let resolvedStage = try fileOperations.resolvedURL(at: move.staging)
        guard resolvedStage.deletingLastPathComponent().path == move.parent.resolvedURL.path else {
            throw pathError("Compensated artifact escaped its pinned parent", move.staging)
        }
    }

    private func removeOwnedRegularFile(
        _ url: URL,
        expectedIdentity: CaptureFileIdentity,
        parent: CaptureDirectoryAuthorization,
        authorization: CaptureStorageAuthorization
    ) throws {
        try revalidateStorageAuthorization(authorization)
        guard let identity = try fileOperations.fileIdentity(at: url),
              identity == expectedIdentity,
              identity.kind == .regularFile
        else { return }
        let resolved = try fileOperations.resolvedURL(at: url)
        guard resolved.deletingLastPathComponent().path == parent.resolvedURL.path else { return }
        try fileOperations.removeItem(at: url)
    }

    private func classifyFailure(
        _ error: Error,
        audioFiles: [CapturedAudioFile],
        transcriptURLs: (staging: URL, final: URL),
        publishedFinalURLs: Set<URL>,
        includeDatabase: Bool
    ) -> CapturePersistenceError {
        var residuals: [URL] = []
        for audio in audioFiles where itemIsPresent(audio.destination.stagingURL) {
            residuals.append(audio.destination.stagingURL)
        }
        for final in publishedFinalURLs where itemIsPresent(final) {
            residuals.append(final)
        }
        if itemIsPresent(transcriptURLs.staging) { residuals.append(transcriptURLs.staging) }
        if publishedFinalURLs.contains(transcriptURLs.final),
           itemIsPresent(transcriptURLs.final) {
            residuals.append(transcriptURLs.final)
        }
        if includeDatabase, itemIsPresent(layout.databaseURL) {
            residuals.append(layout.databaseURL)
        }
        if let prior = error as? CapturePersistenceError {
            residuals.append(contentsOf: prior.residualURLs)
        }
        return CapturePersistenceError(
            message: error.localizedDescription,
            residualURLs: unique(residuals)
        )
    }

    private func itemIsPresent(_ url: URL) -> Bool {
        guard let kind = try? fileOperations.itemKind(at: url) else { return true }
        return kind != .missing
    }

    private func storageAuthorizationIsValid(
        _ authorization: CaptureStorageAuthorization
    ) -> Bool {
        do {
            try revalidateStorageAuthorization(authorization)
            return true
        } catch {
            return false
        }
    }

    private func isInsidePath(_ candidate: String, root: String, allowEqual: Bool) -> Bool {
        if candidate == root { return allowEqual }
        return candidate.hasPrefix(root == "/" ? "/" : root + "/")
    }

    private func pathError(_ message: String, _ url: URL) -> CapturePersistenceError {
        CapturePersistenceError(message: "\(message): \(url.path)", residualURLs: [])
    }

    private func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return urls.filter { seen.insert($0.standardizedFileURL).inserted }
    }

    private func renderMarkdown(
        segments: [TranscriptSegment],
        audioFiles: [CapturedAudioFile],
        audioPaths: [String],
        callDate: Date,
        remoteLabel: String
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm"
        let date = dateFormatter.string(from: callDate)
        let time = timeFormatter.string(from: callDate)

        var lines = [
            "---",
            "type: transcript",
            "date: \(date)",
            "time: \(time)",
            "participants:",
            "  you: \(yamlDoubleQuoted("You"))",
            "  remote: \(yamlDoubleQuoted(remoteLabel))",
            "source: FaceTime",
            "status: unprocessed",
            "audio:",
        ]
        for (audio, path) in zip(audioFiles, audioPaths) {
            lines.append("  - path: \(yamlDoubleQuoted(path))")
            lines.append("    speaker: \(yamlDoubleQuoted(audio.destination.role.rawValue))")
            lines.append(String(format: "    duration: %.1f", audio.duration))
        }
        lines += ["---", "", "# FaceTime — \(date) \(time)", "", "## Audio"]
        for (audio, path) in zip(audioFiles, audioPaths) {
            lines.append(
                "- [\(audio.destination.role.rawValue)](/\(path)) — "
                    + formatDuration(audio.duration)
            )
        }
        lines += ["", "## Transcript", ""]
        for segment in segments.sorted(by: { $0.timestamp < $1.timestamp })
        where !segment.text.isEmpty {
            lines.append(
                "**\(segment.speaker)** `\(formatTime(segment.timestamp))` \(segment.text)"
            )
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private func yamlDoubleQuoted(_ value: String) -> String {
        var encoded = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: encoded += "\\\""
            case 0x5C: encoded += "\\\\"
            case 0x08: encoded += "\\b"
            case 0x09: encoded += "\\t"
            case 0x0A: encoded += "\\n"
            case 0x0C: encoded += "\\f"
            case 0x0D: encoded += "\\r"
            case 0x00 ... 0x1F, 0x7F:
                encoded += String(format: "\\u%04X", scalar.value)
            default:
                encoded.unicodeScalars.append(scalar)
            }
        }
        return encoded + "\""
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }

    private func formatDuration(_ seconds: Double) -> String {
        let minutes = Int(seconds) / 60
        let remainder = Int(seconds) % 60
        return minutes > 0 ? "\(minutes)m \(remainder)s" : "\(remainder)s"
    }
}
