import Foundation
import Darwin

public enum CaptureFileKind: Equatable, Hashable, Sendable {
    case missing
    case regularFile
    case directory
    case symbolicLink
    case other
}

public struct CaptureFileIdentity: Equatable, Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let kind: CaptureFileKind

    public init(device: UInt64, inode: UInt64, kind: CaptureFileKind) {
        self.device = device
        self.inode = inode
        self.kind = kind
    }
}

public struct CaptureDirectoryAuthorization: Equatable, Sendable {
    public let url: URL
    public let resolvedURL: URL
    public let identity: CaptureFileIdentity

    init(url: URL, resolvedURL: URL, identity: CaptureFileIdentity) {
        self.url = url
        self.resolvedURL = resolvedURL
        self.identity = identity
    }
}

public struct CaptureDatabaseAuthorization: Equatable, Sendable {
    public let databaseURL: URL
    public let hubRoot: CaptureDirectoryAuthorization
    public let parent: CaptureDirectoryAuthorization

    init(
        databaseURL: URL,
        hubRoot: CaptureDirectoryAuthorization,
        parent: CaptureDirectoryAuthorization
    ) {
        self.databaseURL = databaseURL
        self.hubRoot = hubRoot
        self.parent = parent
    }
}

public struct CaptureStorageAuthorization: Equatable, Sendable {
    public let hubRoot: CaptureDirectoryAuthorization
    public let transcriptsDirectory: CaptureDirectoryAuthorization
    public let audioDirectory: CaptureDirectoryAuthorization
    public let databaseParent: CaptureDirectoryAuthorization
    public let databaseURL: URL

    init(
        hubRoot: CaptureDirectoryAuthorization,
        transcriptsDirectory: CaptureDirectoryAuthorization,
        audioDirectory: CaptureDirectoryAuthorization,
        databaseParent: CaptureDirectoryAuthorization,
        databaseURL: URL
    ) {
        self.hubRoot = hubRoot
        self.transcriptsDirectory = transcriptsDirectory
        self.audioDirectory = audioDirectory
        self.databaseParent = databaseParent
        self.databaseURL = databaseURL
    }

    public var databaseAuthorization: CaptureDatabaseAuthorization {
        CaptureDatabaseAuthorization(
            databaseURL: databaseURL,
            hubRoot: hubRoot,
            parent: databaseParent
        )
    }
}

public struct CaptureAudioOwnership: Equatable, Sendable {
    public let url: URL
    public let identity: CaptureFileIdentity
    public let parent: CaptureDirectoryAuthorization

    init(
        url: URL,
        identity: CaptureFileIdentity,
        parent: CaptureDirectoryAuthorization
    ) {
        self.url = url
        self.identity = identity
        self.parent = parent
    }
}

public struct CaptureCleanupResult: Equatable, Sendable {
    public let residualURLs: [URL]

    public init(residualURLs: [URL]) {
        self.residualURLs = residualURLs
    }

    public var isComplete: Bool { residualURLs.isEmpty }
}

public protocol CaptureFileOperating {
    func createDirectory(at url: URL) throws
    func itemKind(at url: URL) throws -> CaptureFileKind
    func fileIdentity(at url: URL) throws -> CaptureFileIdentity?
    func resolvedURL(at url: URL) throws -> URL
    func write(_ data: Data, to url: URL) throws
    func moveItem(at source: URL, to destination: URL) throws
    func removeItem(at url: URL) throws
}

public struct LocalCaptureFileOperations: CaptureFileOperating {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func createDirectory(at url: URL) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
    }

    public func itemKind(at url: URL) throws -> CaptureFileKind {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            if errno == ENOENT { return .missing }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Self.kind(for: information.st_mode)
    }

    public func fileIdentity(at url: URL) throws -> CaptureFileIdentity? {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return CaptureFileIdentity(
            device: UInt64(information.st_dev),
            inode: UInt64(information.st_ino),
            kind: Self.kind(for: information.st_mode)
        )
    }

    private static func kind(for mode: mode_t) -> CaptureFileKind {
        switch mode & S_IFMT {
        case S_IFREG: return .regularFile
        case S_IFDIR: return .directory
        case S_IFLNK: return .symbolicLink
        default: return .other
        }
    }

    public func resolvedURL(at url: URL) throws -> URL {
        guard let resolved = realpath(url.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    public func write(_ data: Data, to url: URL) throws {
        let descriptor = open(
            url.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closeRequired = true
        defer {
            if closeRequired { Darwin.close(descriptor) }
        }
        try data.withUnsafeBytes { rawBuffer in
            var offset = 0
            while offset < rawBuffer.count {
                guard let baseAddress = rawBuffer.baseAddress else {
                    throw POSIXError(.EIO)
                }
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
                guard written > 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
        guard fsync(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let closeResult = Darwin.close(descriptor)
        closeRequired = false
        guard closeResult == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    public func moveItem(at source: URL, to destination: URL) throws {
        try fileManager.moveItem(at: source, to: destination)
    }

    public func removeItem(at url: URL) throws {
        try fileManager.removeItem(at: url)
    }
}
