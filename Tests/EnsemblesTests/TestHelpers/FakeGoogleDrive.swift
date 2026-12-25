import Foundation
@_spi(Testing) import EnsemblesGoogleDrive

/// An in-memory model of the parts of the Google Drive v3 REST API that
/// `GoogleDriveCloudFileSystem` calls, served through a `URLProtocol`.
///
/// It keeps two things of real Drive that matter for sync:
/// - Several folders in one parent can have the same name.
/// - A listing can miss an item that another client made a moment ago. While
///   `hidesNewItemsFromOtherClients` is on, a new item is seen only by the client that
///   made it, until `settle()`.
///
/// Answers come newest first (real Drive gives no order without `orderBy`), so code that
/// takes the first answer does not get the oldest copy by luck.
final class FakeGoogleDrive: @unchecked Sendable {

    struct Item {
        let id: String
        var name: String
        var parent: String
        let isFolder: Bool
        var data: Data
        let createdTime: String
        let createdBy: String
        var visibleToOthers: Bool
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]
    private var counter = 0
    private var hiding = false
    private var pageLimit: Int?
    private var oneCreationTime = false
    private var uploads = 0
    private var uploadedNames: [String] = []
    private var downloadedNames: [String] = []
    let driveID = UUID().uuidString

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: FakeGoogleDrive] = [:]

    init() {
        Self.registryLock.withLock { Self.registry[driveID] = self }
    }

    deinit {
        let id = driveID
        Self.registryLock.withLock { _ = Self.registry.removeValue(forKey: id) }
    }

    static func drive(for id: String) -> FakeGoogleDrive? {
        registryLock.withLock { registry[id] }
    }

    /// A file system that talks to this Drive as `client`.
    func makeFileSystem(client: String) -> GoogleDriveCloudFileSystem {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeGoogleDriveURLProtocol.self]
        return GoogleDriveCloudFileSystem(accessToken: "fake:\(driveID):\(client)", sessionConfiguration: config)
    }

    var hidesNewItemsFromOtherClients: Bool {
        get { lock.withLock { hiding } }
        set { lock.withLock { hiding = newValue } }
    }

    /// The most items one files.list page holds (Drive's own default is 100).
    var maximumPageSize: Int? {
        get { lock.withLock { pageLimit } }
        set { lock.withLock { pageLimit = newValue } }
    }

    /// Gives every new item the same `createdTime`, as two items made in one millisecond have.
    var givesEveryItemOneCreationTime: Bool {
        get { lock.withLock { oneCreationTime } }
        set { lock.withLock { oneCreationTime = newValue } }
    }

    /// Lets every client see every item.
    func settle() {
        lock.withLock {
            hiding = false
            for id in items.keys { items[id]!.visibleToOthers = true }
        }
    }

    /// The paths of every folder, one line per folder, so a test can count copies.
    func folderPaths() -> [String] {
        lock.withLock {
            items.values.filter(\.isFolder).map { path(of: $0) }.sorted()
        }
    }

    /// The names of every file (not folder).
    func fileNames() -> [String] {
        lock.withLock { items.values.filter { !$0.isFolder }.map(\.name).sorted() }
    }

    /// The names of the files uploaded so far, with the client, oldest first.
    var uploadLog: [String] { lock.withLock { uploadedNames } }

    /// The names of the files downloaded so far, with the client, oldest first.
    var downloadLog: [String] { lock.withLock { downloadedNames } }

    /// How many files were uploaded so far.
    var uploadCount: Int { lock.withLock { uploads } }

    /// The ID of the folder that holds the item with this name.
    func parentOfItem(named name: String) -> String? {
        lock.withLock { items.values.first { $0.name == name }?.parent }
    }

    /// Removes the newest (or oldest) folder with this path, and what is in it.
    func removeFolder(atPath folderPath: String, newest: Bool) {
        lock.withLock {
            let copies = items.values.filter { $0.isFolder && path(of: $0) == folderPath }.sorted { $0.createdTime < $1.createdTime }
            if let victim = newest ? copies.last : copies.first {
                deleteRecursively(victim.id)
            }
        }
    }

    /// The ID of the oldest folder with this path.
    func oldestFolder(atPath folderPath: String) -> String? {
        lock.withLock {
            items.values.filter { $0.isFolder && path(of: $0) == folderPath }.min { $0.createdTime < $1.createdTime }?.id
        }
    }

    private func path(of item: Item) -> String {
        var parts = [item.name]
        var parent = item.parent
        while parent != "root", let p = items[parent] {
            parts.insert(p.name, at: 0)
            parent = p.parent
        }
        return "/" + parts.joined(separator: "/")
    }

    // MARK: - Requests

    struct Response {
        var status: Int
        var body: Data
    }

    func handle(method: String, url: URL, body: Data, client: String) -> Response {
        lock.withLock { handleLocked(method: method, url: url, body: body, client: client) }
    }

    private func json(_ object: Any, status: Int = 200) -> Response {
        Response(status: status, body: try! JSONSerialization.data(withJSONObject: object))
    }

    private func notFound(_ id: String) -> Response {
        json(["error": ["code": 404, "message": "File not found: \(id)."]], status: 404)
    }

    private func newItem(name: String, parent: String, isFolder: Bool, data: Data, client: String) -> Item {
        counter += 1
        // Same-second creation times are normal; the counter keeps them apart.
        let created = oneCreationTime ? "2026-12-22T10:00:00.000Z"
            : String(format: "2026-12-22T10:00:%02d.%03dZ", (counter / 1000) % 60, counter % 1000)
        let item = Item(id: "id\(counter)-\(client)", name: name, parent: parent, isFolder: isFolder, data: data,
                        createdTime: created, createdBy: client, visibleToOthers: !hiding)
        items[item.id] = item
        return item
    }

    private func entry(_ item: Item) -> [String: Any] {
        var e: [String: Any] = ["id": item.id, "name": item.name, "createdTime": item.createdTime, "parents": [item.parent]]
        e["mimeType"] = item.isFolder ? "application/vnd.google-apps.folder" : "application/octet-stream"
        if !item.isFolder { e["size"] = String(item.data.count) }
        return e
    }

    private func handleLocked(method: String, url: URL, body: Data, client: String) -> Response {
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let query = Dictionary((comps.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        let path = url.path

        if path.hasSuffix("/drive/v3/about") {
            return json(["user": ["emailAddress": "tester@example.com"]])
        }

        if path.hasSuffix("/drive/v3/files") && !path.contains("/upload/") && method == "GET" {
            guard let filter = Self.parse(query["q"] ?? "") else {
                return json(["error": ["code": 400, "message": "Bad query"]], status: 400)
            }
            for id in filter.parents where id != "root" && items[id] == nil {
                return notFound(id)
            }
            var found = items.values
                .filter { filter.parents.contains($0.parent) }
                .filter { filter.name == nil || $0.name == filter.name }
                .filter { filter.folderOnly == false || $0.isFolder }
                .filter { $0.visibleToOthers || $0.createdBy == client }
                .sorted { $0.createdTime > $1.createdTime }
            // Items made in the same millisecond come in no fixed order, as on Drive.
            // Do not use this with maximumPageSize: each page would be cut from a new order.
            if oneCreationTime { found.shuffle() }
            let start = Int(query["pageToken"] ?? "") ?? 0
            let size = min(pageLimit ?? Int.max, Int(query["pageSize"] ?? "") ?? Int.max)
            let end = start + size < found.count ? start + size : found.count
            var answer: [String: Any] = ["files": found[start..<end].map(entry)]
            // Like Drive, the token comes only when `fields` asks for it.
            if end < found.count, (query["fields"] ?? "").contains("nextPageToken") {
                answer["nextPageToken"] = String(end)
            }
            return json(answer)
        }

        if path.hasSuffix("/drive/v3/files") && !path.contains("/upload/") && method == "POST" {
            let meta = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let parent = (meta["parents"] as? [String])?.first ?? "root"
            if parent != "root" && items[parent] == nil { return notFound(parent) }
            let item = newItem(name: meta["name"] as? String ?? "", parent: parent, isFolder: true, data: Data(), client: client)
            return json(["id": item.id])
        }

        if path.hasSuffix("/upload/drive/v3/files") && method == "POST" {
            guard let (meta, data) = Self.parseMultipart(body) else {
                return json(["error": ["code": 400, "message": "Bad upload"]], status: 400)
            }
            let parent = (meta["parents"] as? [String])?.first ?? "root"
            if parent != "root" && items[parent] == nil { return notFound(parent) }
            uploads += 1
            uploadedNames.append((meta["name"] as? String ?? "") + " by " + client)
            let item = newItem(name: meta["name"] as? String ?? "", parent: parent, isFolder: false, data: data, client: client)
            return json(["id": item.id])
        }

        if let range = path.range(of: "/drive/v3/files/") {
            let id = String(path[range.upperBound...])
            guard let item = items[id] else { return notFound(id) }
            if method == "DELETE" {
                deleteRecursively(id)
                return Response(status: 204, body: Data())
            }
            if query["alt"] == "media" {
                downloadedNames.append(item.name + " by " + client)
                return Response(status: 200, body: item.data)
            }
            return json(entry(item))
        }

        return json(["error": ["code": 400, "message": "Not modelled: \(method) \(path)"]], status: 400)
    }

    private func deleteRecursively(_ id: String) {
        for child in items.values where child.parent == id {
            deleteRecursively(child.id)
        }
        items.removeValue(forKey: id)
    }

    // MARK: - Parsing

    struct Filter {
        var parents: [String] = []
        var name: String?
        var folderOnly = false
    }

    /// Reads the query forms the file system sends: clauses joined by `and`, where
    /// the parents clause may be a bracketed `or` of several.
    static func parse(_ q: String) -> Filter? {
        var filter = Filter()
        let idPattern = try! NSRegularExpression(pattern: "'([^']*)' in parents")
        let ns = q as NSString
        for match in idPattern.matches(in: q, range: NSRange(location: 0, length: ns.length)) {
            filter.parents.append(ns.substring(with: match.range(at: 1)))
        }
        if let r = q.range(of: "name='") {
            var name = ""
            var i = r.upperBound
            while i < q.endIndex {
                let c = q[i]
                if c == "\\", q.index(after: i) < q.endIndex {
                    i = q.index(after: i)
                    name.append(q[i])
                } else if c == "'" {
                    break
                } else {
                    name.append(c)
                }
                i = q.index(after: i)
            }
            filter.name = name
        }
        filter.folderOnly = q.contains("mimeType='application/vnd.google-apps.folder'")
        return filter.parents.isEmpty ? nil : filter
    }

    static func parseMultipart(_ body: Data) -> ([String: Any], Data)? {
        let crlf = Data("\r\n\r\n".utf8)
        guard let firstHeaderEnd = body.range(of: crlf) else { return nil }
        let afterHeader = firstHeaderEnd.upperBound
        guard let metaEnd = body.range(of: Data("\r\n--".utf8), in: afterHeader..<body.endIndex) else { return nil }
        let metaData = body.subdata(in: afterHeader..<metaEnd.lowerBound)
        guard let secondHeaderEnd = body.range(of: crlf, in: metaEnd.upperBound..<body.endIndex) else { return nil }
        // The content ends at the closing boundary, the last "\r\n--" in the body.
        guard let closing = body.range(of: Data("\r\n--".utf8), options: .backwards) else { return nil }
        let content = body.subdata(in: secondHeaderEnd.upperBound..<closing.lowerBound)
        guard let meta = (try? JSONSerialization.jsonObject(with: metaData)) as? [String: Any] else { return nil }
        return (meta, content)
    }
}

/// Serves `FakeGoogleDrive` to a `URLSession`. The bearer token names the Drive and the
/// client: `fake:<driveID>:<client>`.
final class FakeGoogleDriveURLProtocol: URLProtocol, @unchecked Sendable {

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let parts = auth.replacingOccurrences(of: "Bearer ", with: "").split(separator: ":").map(String.init)
        guard parts.count == 3, parts[0] == "fake", let drive = FakeGoogleDrive.drive(for: parts[1]), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired))
            return
        }
        let response = drive.handle(method: request.httpMethod ?? "GET", url: url, body: Self.body(of: request), client: parts[2])
        let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
