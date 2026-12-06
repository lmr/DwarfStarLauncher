import XCTest
import Foundation
@testable import HuggingFaceDownloader

final class DefaultHuggingFaceClientTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        resetTokenCache()
    }

    override func tearDown() {
        MockURLProtocol.reset()
        resetTokenCache()
        cleanupTempDirectories()
        super.tearDown()
    }

    // MARK: - resolveFilePath

    func testResolveFilePathDecodesResponse() async throws {
        let lfsOID = String(repeating: "a", count: 64)
        let json = """
        [
          {"type":"file","path":"DeepSeek-V4-Flash.gguf","size":999,"oid":"git-sha1","lfs":{"oid":"\(lfsOID)","size":12345,"url":"https://cdn.hf.co/lfs"}}
        ]
        """
            .data(using: .utf8)!
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 200), json)
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        let result = try await client.resolveFilePath(repo: "antirez/deepseek-v4-gguf", path: "DeepSeek-V4-Flash.gguf")

        XCTAssertEqual(result.path, "DeepSeek-V4-Flash.gguf")
        XCTAssertEqual(result.size, 999)
        XCTAssertEqual(result.oid, "git-sha1")
        XCTAssertEqual(result.type, "file")
        XCTAssertEqual(result.lfs?.size, 12345)
        XCTAssertEqual(result.sha256, lfsOID)
    }

    func testResolveFilePathBuildsCorrectRequest() async throws {
        let json = #"[{"type":"file","path":"DeepSeek-V4-Flash.gguf","size":1,"oid":"o","lfs":null}]"#.data(using: .utf8)!
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 200), json)
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        _ = try await client.resolveFilePath(repo: "antirez/deepseek-v4-gguf", path: "DeepSeek-V4-Flash.gguf")

        let request = MockURLProtocol.requests.last!
        XCTAssertEqual(request.url?.absoluteString,
                       "https://huggingface.co/api/models/antirez/deepseek-v4-gguf/paths-info/main")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: [String]])
        XCTAssertEqual(payload["paths"], ["DeepSeek-V4-Flash.gguf"])
    }

    func testResolveFilePathThrowsTypedHTTPError() async {
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 404), Data())
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        do {
            _ = try await client.resolveFilePath(repo: "r", path: "p")
            XCTFail("Expected notFound error")
        } catch {
            XCTAssertEqual((error as? HFClientError), .notFound)
        }
    }

    func testResolveFilePathThrowsNotFoundWhenRequestedPathIsAbsent() async {
        let json = #"[{"type":"file","path":"other.gguf"}]"#.data(using: .utf8)!
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 200), json)
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        do {
            _ = try await client.resolveFilePath(repo: "r", path: "p")
            XCTFail("Expected notFound error")
        } catch {
            XCTAssertEqual((error as? HFClientError), .notFound)
        }
    }

    // MARK: - resolveDownloadUrl

    func testResolveDownloadUrlUsesResolvePathAndReadsHeaders() async throws {
        let lfsOID = String(repeating: "b", count: 64)
        MockURLProtocol.requestHandler = { request in
            (
                makeResponse(
                    request: request,
                    status: 200,
                    headers: ["X-Linked-Etag": "\"\(lfsOID)\"", "X-Linked-Size": "42"]
                ),
                Data()
            )
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        let result = try await client.resolveDownloadUrl(repo: "antirez/deepseek-v4-gguf", path: "file.gguf")

        XCTAssertEqual(result.location, "https://huggingface.co/antirez/deepseek-v4-gguf/resolve/main/file.gguf")
        XCTAssertEqual(result.lfs?.oid, lfsOID)
        XCTAssertEqual(result.lfs?.size, 42)

        let request = MockURLProtocol.requests.last!
        XCTAssertEqual(request.httpMethod, "HEAD")
        XCTAssertEqual(request.url?.absoluteString, result.location)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "*/*")
    }

    func testResolveDownloadUrlThrowsTypedHTTPError() async {
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 500), Data())
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        do {
            _ = try await client.resolveDownloadUrl(repo: "r", path: "p")
            XCTFail("Expected httpError")
        } catch {
            XCTAssertEqual((error as? HFClientError), .httpError(500))
        }
    }

    // MARK: - listFiles

    func testListFilesDecodesArray() async throws {
        let json = """
        [
          {"type":"directory","path":"UD-Q4_K_XL"},
          {"type":"file","path":"UD-Q4_K_XL/a.gguf","size":10,"oid":"o1","lfs":null},
          {"type":"file","path":"b.gguf","size":20,"oid":"o2","lfs":null}
        ]
        """.data(using: .utf8)!
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 200), json)
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        let result = try await client.listFiles(repo: "antirez/deepseek-v4-gguf", path: "")

        XCTAssertEqual(result.count, 3)
        XCTAssertEqual(result[0].type, "directory")
        XCTAssertNil(result[0].size)
        XCTAssertNil(result[0].oid)
        XCTAssertEqual(result[2].size, 20)
        XCTAssertEqual(MockURLProtocol.requests.last?.url?.absoluteString,
                       "https://huggingface.co/api/models/antirez/deepseek-v4-gguf/tree/main")
        XCTAssertEqual(MockURLProtocol.requests.last?.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testListFilesThrowsTypedHTTPError() async {
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 403), Data())
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        do {
            _ = try await client.listFiles(repo: "r")
            XCTFail("Expected forbidden error")
        } catch {
            XCTAssertEqual((error as? HFClientError), .forbidden)
        }
    }

    // MARK: - Auth header

    func testResolveFilePathSetsBearerTokenFromTokenStore() async throws {
        resetTokenCache()
        let store = ConfigTokenStore(fileURL: makeTempConfigURL())
        try store.save("test-token")

        let json = #"[{"path":"p","size":1,"oid":"o","lfs":null}]"#.data(using: .utf8)!
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 200), json)
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession(), tokenStore: store)
        _ = try await client.resolveFilePath(repo: "r", path: "p")

        XCTAssertEqual(MockURLProtocol.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
    }

    // MARK: - Decoding failures

    func testResolveFilePathPropagatesDecodingError() async {
        let bad = Data("not json".utf8)
        MockURLProtocol.requestHandler = { request in
            (makeResponse(request: request, status: 200), bad)
        }

        let client = DefaultHuggingFaceClient(session: makeMockSession())
        do {
            _ = try await client.resolveFilePath(repo: "r", path: "p")
            XCTFail("Expected decoding error")
        } catch {
            // Any error other than HFClientError is acceptable (DecodingError).
            XCTAssertFalse(error is HFClientError)
        }
    }
}
