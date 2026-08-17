import Foundation

public struct CaptureID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public var description: String {
        rawValue.uuidString.lowercased()
    }
}

public enum CaptureAudioRole: String, CaseIterable, Codable, Sendable {
    case you
    case remote
}

public struct CaptureAudioDestination: Equatable, Sendable {
    public let stagingURL: URL
    public let finalURL: URL
    public let role: CaptureAudioRole

    public init(stagingURL: URL, finalURL: URL, role: CaptureAudioRole) {
        self.stagingURL = stagingURL
        self.finalURL = finalURL
        self.role = role
    }
}

public struct CapturedAudioFile: Equatable, Sendable {
    public let destination: CaptureAudioDestination
    public let duration: Double
    public let ownership: CaptureAudioOwnership?

    public init(
        destination: CaptureAudioDestination,
        duration: Double,
        ownership: CaptureAudioOwnership? = nil
    ) {
        self.destination = destination
        self.duration = duration
        self.ownership = ownership
    }
}

public struct TranscriptSegment: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let speaker: String
    public let text: String

    public init(timestamp: TimeInterval, speaker: String, text: String) {
        self.timestamp = timestamp
        self.speaker = speaker
        self.text = text
    }
}

public struct CaptureAudioArtifact: Equatable, Sendable {
    public let assetID: Int64
    public let url: URL
    public let role: CaptureAudioRole
    public let duration: Double

    public init(assetID: Int64, url: URL, role: CaptureAudioRole, duration: Double) {
        self.assetID = assetID
        self.url = url
        self.role = role
        self.duration = duration
    }
}

public struct CaptureArtifactBundle: Equatable, Sendable {
    public let captureID: CaptureID
    public let transcriptAssetID: Int64
    public let transcriptURL: URL
    public let audio: [CaptureAudioArtifact]
    public let databaseURL: URL

    public init(
        captureID: CaptureID,
        transcriptAssetID: Int64,
        transcriptURL: URL,
        audio: [CaptureAudioArtifact],
        databaseURL: URL
    ) {
        self.captureID = captureID
        self.transcriptAssetID = transcriptAssetID
        self.transcriptURL = transcriptURL
        self.audio = audio
        self.databaseURL = databaseURL
    }

    public var artifactURLs: [URL] {
        [transcriptURL] + audio.map(\.url)
    }
}

public struct CaptureStorageLayout: Equatable, Sendable {
    public let hubRoot: URL
    public let transcriptsDirectory: URL
    public let audioDirectory: URL
    public let databaseURL: URL

    public init(hubRoot: URL) {
        let standardizedRoot = hubRoot.standardizedFileURL
        self.init(
            hubRoot: standardizedRoot,
            transcriptsDirectory: standardizedRoot
                .appendingPathComponent("capture/transcripts", isDirectory: true),
            audioDirectory: standardizedRoot
                .appendingPathComponent("assets/audio", isDirectory: true),
            databaseURL: standardizedRoot.appendingPathComponent("assets/assets.db")
        )
    }

    public init(
        hubRoot: URL,
        transcriptsDirectory: URL,
        audioDirectory: URL,
        databaseURL: URL
    ) {
        self.hubRoot = hubRoot.standardizedFileURL
        self.transcriptsDirectory = transcriptsDirectory.standardizedFileURL
        self.audioDirectory = audioDirectory.standardizedFileURL
        self.databaseURL = databaseURL.standardizedFileURL
    }

    public static let standard = CaptureStorageLayout(
        hubRoot: URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("claude-hub", isDirectory: true)
    )

    public func audioDestination(
        captureID: CaptureID,
        callDate: Date,
        role: CaptureAudioRole
    ) -> CaptureAudioDestination {
        let filename = "facetime-\(Self.slug(callDate))-\(captureID)-\(role.rawValue).wav"
        return CaptureAudioDestination(
            stagingURL: audioDirectory.appendingPathComponent(".\(filename).staging"),
            finalURL: audioDirectory.appendingPathComponent(filename),
            role: role
        )
    }

    public func transcriptURLs(
        captureID: CaptureID,
        callDate: Date
    ) -> (staging: URL, final: URL) {
        let filename = "facetime-\(Self.slug(callDate))-\(captureID).md"
        return (
            transcriptsDirectory.appendingPathComponent(".\(filename).staging"),
            transcriptsDirectory.appendingPathComponent(filename)
        )
    }

    public func relativePath(for url: URL) throws -> String {
        let root = hubRoot.standardizedFileURL.pathComponents
        let candidate = url.standardizedFileURL.pathComponents
        guard candidate.count > root.count,
              Array(candidate.prefix(root.count)) == root
        else {
            throw CapturePersistenceError(
                message: "Capture artifact is outside the configured vault root: \(url.path)",
                residualURLs: []
            )
        }
        return candidate.dropFirst(root.count).joined(separator: "/")
    }

    private static func slug(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: date)
    }
}

public struct CapturePersistenceError: LocalizedError, Sendable {
    public let message: String
    public let residualURLs: [URL]

    public init(message: String, residualURLs: [URL]) {
        self.message = message
        self.residualURLs = residualURLs
    }

    public var errorDescription: String? { message }
}
