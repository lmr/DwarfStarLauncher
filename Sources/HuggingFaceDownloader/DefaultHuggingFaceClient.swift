import Foundation

// MARK: - DefaultHuggingFaceClient

public final class DefaultHuggingFaceClient: HuggingFaceClient {

    private let session: URLSession
    private let tokenStore: ConfigTokenStore
    private let baseURL = "https://huggingface.co"

    /// - Parameters:
    ///   - session: URLSession used for requests (inject a mock in tests).
    ///   - tokenStore: token store used for Bearer auth (inject a temp-backed store in tests).
    public init(session: URLSession = .shared, tokenStore: ConfigTokenStore = ConfigTokenStore()) {
        self.session = session
        self.tokenStore = tokenStore
    }

    public func resolveFilePath(repo: String, path: String) async throws -> ResolvedFilePath {
        let url = try makeURL(pathComponents: ["api", "models", repo, "paths-info", "main"])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(PathsInfoRequest(paths: [path]))
        if let token = resolveToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        _ = try validate(response)

        let entries = try JSONDecoder().decode([ResolvedFilePath].self, from: data)
        guard let entry = entries.first(where: { $0.path == path }) else {
            throw HFClientError.notFound
        }
        return entry
    }

    public func resolveDownloadUrl(repo: String, path: String) async throws -> DownloadUrl {
        let url = try makeURL(pathComponents: [repo, "resolve", "main", path])
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        if let token = resolveToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (_, response) = try await session.data(for: request)
        let httpResponse = try validate(response)
        let location = httpResponse.url?.absoluteString ?? url.absoluteString

        let linkedOID = httpResponse.value(forHTTPHeaderField: "X-Linked-Etag")?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let linkedSize = httpResponse.value(forHTTPHeaderField: "X-Linked-Size")
            .flatMap(Int64.init)
        let lfs: LfsInfo?
        if let linkedOID, let linkedSize {
            lfs = LfsInfo(oid: linkedOID, size: linkedSize, url: nil)
        } else {
            lfs = nil
        }

        return DownloadUrl(location: location, lfs: lfs)
    }

    public func listFiles(repo: String, path: String = "") async throws -> [ResolvedFilePath] {
        var pathComponents = ["api", "models", repo, "tree", "main"]
        if !path.isEmpty {
            pathComponents.append(path)
        }
        let url = try makeURL(pathComponents: pathComponents)
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = resolveToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        _ = try validate(response)
        return try JSONDecoder().decode([ResolvedFilePath].self, from: data)
    }

    private struct PathsInfoRequest: Encodable {
        let paths: [String]
    }

    private func makeURL(pathComponents: [String]) throws -> URL {
        guard var components = URLComponents(string: baseURL) else {
            throw HFClientError.invalidURL
        }

        let encodedPath = pathComponents
            .flatMap { $0.split(separator: "/", omittingEmptySubsequences: true) }
            .map { segment in
                segment.addingPercentEncoding(withAllowedCharacters: Self.urlPathSegmentAllowed)
            }

        guard encodedPath.allSatisfy({ $0 != nil }) else {
            throw HFClientError.invalidURL
        }
        components.percentEncodedPath = "/" + encodedPath.compactMap { $0 }.joined(separator: "/")
        guard let url = components.url else {
            throw HFClientError.invalidURL
        }
        return url
    }

    private static let urlPathSegmentAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~!$&'()*+,;=:@")
        return allowed
    }()

    private func validate(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw HFClientError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw HFClientError.forStatusCode(httpResponse.statusCode)
        }
        return httpResponse
    }

    private func resolveToken() -> String? {
        // Config file token (cached in memory) takes priority so size resolution
        // and the actual download use the same credentials.
        let tokenStore = tokenStore
        if let token = tokenStore.load(), !token.isEmpty {
            return token
        }

        if let env = ProcessInfo.processInfo.environment["HF_TOKEN"], !env.isEmpty {
            return env
        }
        let cachePath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/token")
        if let token = try? String(contentsOf: cachePath).trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return token
        }
        return nil
    }
}

// MARK: - Errors

public enum HFClientError: LocalizedError, Equatable {
    case unauthorized
    case forbidden
    case notFound
    case rateLimited
    case httpError(Int)
    case invalidURL
    case invalidResponse

    fileprivate static func forStatusCode(_ statusCode: Int) -> HFClientError {
        switch statusCode {
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 429: return .rateLimited
        default: return .httpError(statusCode)
        }
    }

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Authentication failed for Hugging Face Hub."
        case .forbidden:
            return "Access to this Hugging Face Hub resource is forbidden."
        case .notFound:
            return "File not found on Hugging Face Hub."
        case .rateLimited:
            return "Hugging Face Hub rate limit exceeded."
        case .httpError(let statusCode):
            return "Hugging Face Hub returned HTTP \(statusCode)."
        case .invalidURL:
            return "Could not construct a valid Hugging Face Hub URL."
        case .invalidResponse:
            return "Invalid response from Hugging Face Hub."
        }
    }
}
