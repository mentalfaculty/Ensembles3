import Testing
import Foundation
@_spi(Testing) import EnsemblesPCloud
@_spi(Testing) import Ensembles

/// Intercepts the pCloud session's requests. Reads the whole upload body
/// stream (as a server would) unless told to cut the connection part way.
final class PCloudMockURLProtocol: URLProtocol, @unchecked Sendable {

    enum Behaviour {
        case succeed
        case resultCode(Int)
        case cutOffAfter(bytes: Int)
        /// A proxy's error page that repeats the request URL.
        case errorPage(status: Int)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _behaviour: Behaviour = .succeed
    nonisolated(unsafe) private static var _requests: [(request: URLRequest, body: Data)] = []

    static var behaviour: Behaviour {
        get { lock.withLock { _behaviour } }
        set { lock.withLock { _behaviour = newValue } }
    }
    static var requests: [(request: URLRequest, body: Data)] { lock.withLock { _requests } }
    static func reset(_ newBehaviour: Behaviour) {
        lock.withLock { _behaviour = newBehaviour; _requests = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let behaviour = Self.behaviour
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
                if case .cutOffAfter(let limit) = behaviour, body.count >= limit { break }
            }
            stream.close()
        }
        Self.lock.withLock { Self._requests.append((request, body)) }

        if case .cutOffAfter = behaviour {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if case .errorPage(let status) = behaviour {
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("[\"blocked: \(request.url!.absoluteString)\"]".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let result: Int
        if case .resultCode(let code) = behaviour { result = code } else { result = 0 }
        let json = try! JSONSerialization.data(withJSONObject: ["result": result, "metadata": [["name": "f"]]])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: json)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("PCloudUploadStreaming", .serialized)
struct PCloudUploadStreamingTests {

    let rootDir: URL
    /// Body files present before the test (another suite's, or a crashed run's).
    /// The folder is shared, so the test never deletes it; it checks for new files.
    let bodyFilesBefore: Set<String>

    init() throws {
        rootDir = FileManager.default.temporaryDirectory.appendingPathComponent("PCloudUploadStreamingTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        bodyFilesBefore = Set((try? FileManager.default.contentsOfDirectory(atPath: PCloudCloudFileSystem.multipartBodyDirectory.path)) ?? [])
    }

    private func makeFileSystem() -> PCloudCloudFileSystem {
        let fs = PCloudCloudFileSystem(accessToken: "test-token", apiBaseURL: URL(string: "https://api.pcloud.test")!)
        fs.urlProtocolClassesForTesting = [PCloudMockURLProtocol.self]
        return fs
    }

    /// A deterministic, non-repeating-looking byte pattern of the given size.
    private func writeTestFile(named name: String, size: Int) throws -> (URL, Data) {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var x: UInt32 = 2463534242
            for i in 0..<size {
                x ^= x << 13; x ^= x >> 17; x ^= x << 5
                bytes[i] = UInt8(truncatingIfNeeded: x)
            }
        }
        let url = rootDir.appendingPathComponent(name)
        try data.write(to: url)
        return (url, data)
    }

    /// The body exactly as the in-memory builder before 3.1.x made it, which is
    /// what every Ensembles version reading pCloud has seen.
    private func legacyBody(fileData: Data, fileName: String, boundary: String) -> Data {
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }

    private func leftoverBodyFiles() -> Set<String> {
        let now = Set((try? FileManager.default.contentsOfDirectory(atPath: PCloudCloudFileSystem.multipartBodyDirectory.path)) ?? [])
        return now.subtracting(bodyFilesBefore)
    }

    private func boundary(of request: URLRequest) -> String? {
        let type = request.value(forHTTPHeaderField: "Content-Type") ?? ""
        return type.components(separatedBy: "boundary=").dropFirst().first
    }

    @Test("The log of an error page leaves out the query value", arguments: [200, 502])
    func errorPageLogLeavesOutQuery(status: Int) async throws {
        PCloudMockURLProtocol.reset(.errorPage(status: status))
        let fs = makeFileSystem()
        nonisolated(unsafe) var lines: [String] = []
        let lock = NSLock()
        await LogCapture.$observer.withValue({ line, _ in lock.withLock { lines.append(line) } }) {
            _ = try? await fs.contentsOfDirectory(atPath: "/ens/events")
        }
        #expect(lines.contains { $0.contains("access_token=…") })
        #expect(!lines.contains { $0.contains("test-token") })
    }

    /// Uses a real connection that is refused, because the mock's errors do not hold the
    /// URL that `URLSession` adds to a real one.
    @Test("A network error keeps its code and does not hold the request URL", arguments: ["upload", "list", "download"])
    func networkErrorHoldsNoURL(operation: String) async throws {
        let baseURL = URL(string: "http://127.0.0.1:1")!
        let (fileURL, _) = try writeTestFile(named: "a.cdeevent", size: 100)
        let fs = PCloudCloudFileSystem(accessToken: "test-token", apiBaseURL: baseURL)

        // Control: the same failure without the backend does hold the URL.
        let plainError = await #expect(throws: URLError.self) {
            _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:1/list?access_token=test-token")!)
        }
        #expect(try "\(#require(plainError))".contains("test-token"))

        let error = await #expect(throws: URLError.self) {
            switch operation {
            case "upload": try await fs.uploadLocalFile(atPath: fileURL.path, toPath: "/ens/events/a.cdeevent")
            case "list": _ = try await fs.contentsOfDirectory(atPath: "/ens/events")
            default: try await fs.downloadFile(atPath: "/ens/events/a.cdeevent", toLocalFile: fileURL.path + ".copy")
            }
        }

        let unwrapped = try #require(error)
        #expect(unwrapped.code == plainError?.code)
        #expect(unwrapped.localizedDescription == plainError?.localizedDescription)
        #expect(unwrapped.failingURL == nil)
        for text in ["\(unwrapped)", String(reflecting: unwrapped), "\(unwrapped as NSError)", "\((unwrapped as NSError).userInfo)"] {
            #expect(!text.contains("test-token") && !text.contains("127.0.0.1"))
        }
    }

    @Test("A 20 MB upload sends the same bytes as the in-memory body, and leaves no temporary file")
    func largeUploadIsByteIdentical() async throws {
        PCloudMockURLProtocol.reset(.succeed)
        let (fileURL, fileData) = try writeTestFile(named: "big.cdedata", size: 20 * 1024 * 1024 + 123)

        try await makeFileSystem().uploadLocalFile(atPath: fileURL.path, toPath: "/ens/data/big.cdedata")

        let requests = PCloudMockURLProtocol.requests
        #expect(requests.count == 1)
        let (request, body) = try #require(requests.first)
        let requestBoundary = try #require(boundary(of: request))
        #expect(body == legacyBody(fileData: fileData, fileName: "big.cdedata", boundary: requestBoundary))
        #expect(body.count == fileData.count + legacyBody(fileData: Data(), fileName: "big.cdedata", boundary: requestBoundary).count)

        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(URLQueryItem(name: "nopartial", value: "1")))
        #expect(query.contains(URLQueryItem(name: "path", value: "/ens/data")))
        #expect(query.contains(URLQueryItem(name: "filename", value: "big.cdedata")))
        #expect(request.httpMethod == "POST")
        #expect(leftoverBodyFiles().isEmpty)
    }

    @Test("An empty file uploads as an empty part")
    func emptyFileUpload() async throws {
        PCloudMockURLProtocol.reset(.succeed)
        let (fileURL, fileData) = try writeTestFile(named: "empty", size: 0)
        try await makeFileSystem().uploadLocalFile(atPath: fileURL.path, toPath: "/ens/empty")
        let (request, body) = try #require(PCloudMockURLProtocol.requests.first)
        let requestBoundary = try #require(boundary(of: request))
        #expect(body == legacyBody(fileData: fileData, fileName: "empty", boundary: requestBoundary))
        #expect(leftoverBodyFiles().isEmpty)
    }

    @Test("A connection cut off mid-upload throws, asks pCloud to drop the partial file, and leaves no temporary file")
    func cutOffUploadThrows() async throws {
        PCloudMockURLProtocol.reset(.cutOffAfter(bytes: 1024 * 1024))
        let (fileURL, _) = try writeTestFile(named: "cut.cdedata", size: 4 * 1024 * 1024)

        await #expect(throws: (any Error).self) {
            try await makeFileSystem().uploadLocalFile(atPath: fileURL.path, toPath: "/ens/data/cut.cdedata")
        }

        let (request, body) = try #require(PCloudMockURLProtocol.requests.first)
        #expect(body.count < 4 * 1024 * 1024, "The mock must really have cut the body off")
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(URLQueryItem(name: "nopartial", value: "1")))
        #expect(leftoverBodyFiles().isEmpty)
    }

    @Test("A pCloud error result throws and leaves no temporary file")
    func serverErrorThrows() async throws {
        PCloudMockURLProtocol.reset(.resultCode(2003))
        let (fileURL, _) = try writeTestFile(named: "denied", size: 1000)
        await #expect(throws: EnsembleError.self) {
            try await makeFileSystem().uploadLocalFile(atPath: fileURL.path, toPath: "/ens/denied")
        }
        #expect(PCloudMockURLProtocol.requests.count == 1)
        #expect(leftoverBodyFiles().isEmpty)
    }

    @Test("A missing local file throws before anything is sent")
    func missingLocalFileSendsNothing() async throws {
        PCloudMockURLProtocol.reset(.succeed)
        let missing = rootDir.appendingPathComponent("does-not-exist")
        await #expect(throws: (any Error).self) {
            try await makeFileSystem().uploadLocalFile(atPath: missing.path, toPath: "/ens/missing")
        }
        #expect(PCloudMockURLProtocol.requests.isEmpty)
        #expect(leftoverBodyFiles().isEmpty)
    }

    @Test("The body file holds exactly the in-memory body")
    func bodyFileMatchesLegacyBody() throws {
        let (fileURL, fileData) = try writeTestFile(named: "direct", size: 3 * 1024 * 1024 + 7)
        let bodyURL = try PCloudCloudFileSystem.makeMultipartBodyFile(forFileAt: fileURL, fileName: "direct", boundary: "B0UNDARY")
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        #expect(try Data(contentsOf: bodyURL) == legacyBody(fileData: fileData, fileName: "direct", boundary: "B0UNDARY"))
    }
}
