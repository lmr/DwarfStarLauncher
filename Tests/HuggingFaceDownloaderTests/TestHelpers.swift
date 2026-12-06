import XCTest
import Foundation
@testable import HuggingFaceDownloader

// MARK: - Mock URLProtocol
//
// Intercepts every URLSession request and serves canned responses, so
// DefaultHuggingFaceClient can be tested without network access.

final class MockURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var capturedRequest = request
        if let bodyStream = request.httpBodyStream {
            bodyStream.open()
            defer { bodyStream.close() }

            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while bodyStream.hasBytesAvailable {
                let count = bodyStream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            capturedRequest.httpBody = body
        }
        Self.requests.append(capturedRequest)
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func reset() {
        requests = []
        requestHandler = nil
    }
}

func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    return URLSession(configuration: config)
}

func makeResponse(request: URLRequest, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url ?? URL(string: "https://huggingface.co")!,
                    statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
}

// MARK: - Temp file helpers

var tempCounter = 0
var createdTempDirectories: [URL] = []

func makeTempDirectory() -> URL {
    tempCounter += 1
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("DwarfStarTests-\(ProcessInfo.processInfo.processIdentifier)-\(tempCounter)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    createdTempDirectories.append(dir)
    return dir
}

func cleanupTempDirectories() {
    for directory in createdTempDirectories {
        try? FileManager.default.removeItem(at: directory)
    }
    createdTempDirectories.removeAll()
}

func makeTempConfigURL() -> URL {
    makeTempDirectory().appendingPathComponent("config.json")
}

/// Exercises the delete path on a temp-backed store so tests are isolated from
/// each other and no real user config file is touched.
func resetTokenCache() {
    let store = ConfigTokenStore(fileURL: makeTempConfigURL())
    try? store.delete()
}
