import Foundation

// MARK: - ResolvedFilePath

public struct ResolvedFilePath: Codable, Equatable {
    public let path: String
    public let size: Int64?
    public let oid: String?
    public let type: String?
    public let lfs: LfsInfo?

    public init(
        path: String,
        size: Int64? = nil,
        oid: String? = nil,
        type: String? = nil,
        lfs: LfsInfo? = nil
    ) {
        self.path = path
        self.size = size
        self.oid = oid
        self.type = type
        self.lfs = lfs
    }

    /// The SHA-256 of the file contents, when the entry is backed by Git LFS.
    ///
    /// Hugging Face's top-level `oid` is a Git object ID and is commonly a
    /// 40-character SHA-1. The LFS OID identifies the actual file contents and
    /// is the value suitable for download integrity checks.
    public var sha256: String? {
        guard let oid = lfs?.oid,
              oid.count == 64,
              oid.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return oid.lowercased()
    }
}

public struct LfsInfo: Codable, Equatable {
    public let oid: String
    public let size: Int64
    public let url: String?

    public init(oid: String, size: Int64, url: String?) {
        self.oid = oid
        self.size = size
        self.url = url
    }
}

// MARK: - DownloadUrl

public struct DownloadUrl: Codable, Equatable {
    public let location: String
    public let lfs: LfsInfo?

    public init(location: String, lfs: LfsInfo?) {
        self.location = location
        self.lfs = lfs
    }
}

// MARK: - HuggingFaceClient

public protocol HuggingFaceClient {
    func resolveFilePath(repo: String, path: String) async throws -> ResolvedFilePath
    func resolveDownloadUrl(repo: String, path: String) async throws -> DownloadUrl
    func listFiles(repo: String, path: String) async throws -> [ResolvedFilePath]
}
