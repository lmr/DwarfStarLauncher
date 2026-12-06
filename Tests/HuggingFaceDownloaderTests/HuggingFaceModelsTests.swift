import XCTest
import Foundation
@testable import HuggingFaceDownloader

final class HuggingFaceModelsTests: XCTestCase {

    // MARK: - Codable round-trips

    func testResolvedFilePathCodableRoundTrip() throws {
        let model = ResolvedFilePath(
            path: "models/a.gguf",
            size: 86_720_111_488,
            oid: "git-sha1",
            type: "file",
            lfs: LfsInfo(oid: String(repeating: "a", count: 64), size: 86_720_111_488, url: nil)
        )
        let data = try JSONEncoder().encode(model)
        let decoded = try JSONDecoder().decode(ResolvedFilePath.self, from: data)
        XCTAssertEqual(decoded, model)
    }

    func testResolvedFilePathDecodesLfsInfo() throws {
        let lfsOID = String(repeating: "c", count: 64)
        let json = """
        {"type":"file","path":"p","size":10,"oid":"o","lfs":{"oid":"\(lfsOID)","size":9,"url":"https://x"}}
        """
        let decoded = try JSONDecoder().decode(ResolvedFilePath.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.type, "file")
        XCTAssertEqual(decoded.lfs?.oid, lfsOID)
        XCTAssertEqual(decoded.lfs?.size, 9)
        XCTAssertEqual(decoded.lfs?.url, "https://x")
    }

    func testResolvedFilePathAllowsDirectoryEntriesWithoutFileMetadata() throws {
        let json = #"{"type":"directory","path":"UD-Q4_K_XL"}"#
        let decoded = try JSONDecoder().decode(ResolvedFilePath.self, from: Data(json.utf8))

        XCTAssertEqual(decoded.type, "directory")
        XCTAssertNil(decoded.size)
        XCTAssertNil(decoded.oid)
        XCTAssertNil(decoded.lfs)
        XCTAssertNil(decoded.sha256)
    }

    func testResolvedFilePathSha256UsesOnlyValidLfsOid() throws {
        let valid = String(repeating: "D", count: 64)
        let model = ResolvedFilePath(
            path: "p",
            size: 10,
            oid: String(repeating: "e", count: 40),
            lfs: LfsInfo(oid: valid, size: 10, url: nil)
        )
        XCTAssertEqual(model.sha256, valid.lowercased())

        let invalid = ResolvedFilePath(
            path: "p",
            size: 10,
            oid: String(repeating: "f", count: 64),
            lfs: LfsInfo(oid: "not-a-sha256", size: 10, url: nil)
        )
        XCTAssertNil(invalid.sha256)
    }

    func testDownloadUrlCodableRoundTrip() throws {
        let model = DownloadUrl(location: "https://cdn.hf.co/f.gguf", lfs: LfsInfo(oid: "o", size: 5, url: "https://u"))
        let data = try JSONEncoder().encode(model)
        let decoded = try JSONDecoder().decode(DownloadUrl.self, from: data)
        XCTAssertEqual(decoded, model)
    }

    // MARK: - Error descriptions

    func testHFClientErrorDescriptions() {
        XCTAssertEqual(HFClientError.unauthorized.errorDescription, "Authentication failed for Hugging Face Hub.")
        XCTAssertEqual(HFClientError.forbidden.errorDescription, "Access to this Hugging Face Hub resource is forbidden.")
        XCTAssertEqual(HFClientError.notFound.errorDescription, "File not found on Hugging Face Hub.")
        XCTAssertEqual(HFClientError.rateLimited.errorDescription, "Hugging Face Hub rate limit exceeded.")
        XCTAssertEqual(HFClientError.httpError(500).errorDescription, "Hugging Face Hub returned HTTP 500.")
    }
}
