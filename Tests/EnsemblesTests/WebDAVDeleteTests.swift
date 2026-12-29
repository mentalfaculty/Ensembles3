import Testing
import Foundation
import Ensembles
@_spi(Testing) import EnsemblesWebDAV

/// A server that, like nginx, refuses to delete a folder without a slash at the end.
private final class FolderSlashServer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var paths: [String] = []
    static func takePaths() -> [String] { lock.withLock { defer { paths = [] }; return paths } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let path = request.url!.path(percentEncoded: true)
        Self.lock.withLock { Self.paths.append("\(request.httpMethod!) \(path)") }
        let status = path.contains("missing") ? 404 : path.contains("locked") || path.hasSuffix("folder") ? 409 : 204
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite("WebDAVDelete", .serialized)
struct WebDAVDeleteTests {
    private func makeFileSystem() -> WebDAVCloudFileSystem {
        let fs = WebDAVCloudFileSystem(baseURL: URL(string: "https://dav.test/root")!)
        fs.urlProtocolClassesForTesting = [FolderSlashServer.self]
        _ = FolderSlashServer.takePaths()
        return fs
    }

    @Test("A folder that the server refuses without a slash is deleted with one")
    func retriesWithSlash() async throws {
        try await makeFileSystem().removeItem(atPath: "/folder")
        #expect(FolderSlashServer.takePaths() == ["DELETE /root/folder", "DELETE /root/folder/"])
    }

    @Test("A delete that works is sent once")
    func noRetryAfterSuccess() async throws {
        try await makeFileSystem().removeItem(atPath: "/file.cdeevent")
        #expect(FolderSlashServer.takePaths() == ["DELETE /root/file.cdeevent"])
    }

    @Test("Other failures are not repeated, and a second refusal is an error", arguments: [("/missing", 1), ("/locked", 2)])
    func failures(path: String, requests: Int) async throws {
        let fs = makeFileSystem()
        await #expect(throws: EnsembleError.serverError) { try await fs.removeItem(atPath: path) }
        #expect(FolderSlashServer.takePaths().count == requests)
    }
}
