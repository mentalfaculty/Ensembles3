import Testing
import Foundation
import Security
@_spi(Auth) @_spi(Testing) import Ensembles
@_spi(Testing) import EnsemblesGoogleDrive
@_spi(Testing) import EnsemblesOneDrive
import EnsemblesPCloud
@_spi(Testing) import EnsemblesSupabase

/// A storage in memory that can fail on request, like a Keychain on a locked phone.
private final class TestStorage: CredentialStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String: Data] = [:]
    private var _loadError: (any Error)?
    private var _writeError: (any Error)?
    private var _loads = 0
    private var _writes = 0

    var items: [String: Data] { get { lock.withLock { _items } } set { lock.withLock { _items = newValue } } }
    var loadError: (any Error)? { get { lock.withLock { _loadError } } set { lock.withLock { _loadError = newValue } } }
    var writeError: (any Error)? { get { lock.withLock { _writeError } } set { lock.withLock { _writeError = newValue } } }
    var loads: Int { lock.withLock { _loads } }
    var writes: Int { lock.withLock { _writes } }

    func loadCredential(forKey key: String) throws -> Data? {
        try lock.withLock {
            _loads += 1
            if let _loadError { throw _loadError }
            return _items[key]
        }
    }
    func saveCredential(_ data: Data, forKey key: String) throws {
        try lock.withLock {
            _writes += 1
            if let _writeError { throw _writeError }
            _items[key] = data
        }
    }
    func deleteCredential(forKey key: String) throws {
        try lock.withLock {
            _writes += 1
            if let _writeError { throw _writeError }
            _items[key] = nil
        }
    }
}

private struct StorageLocked: Error, Equatable {}
private typealias KeychainError = KeychainCredentialStorage.KeychainError

private let googleKey = "com.ensembles.googledrive.client"
private let oneDriveKey = "com.ensembles.onedrive.client"
private let pCloudKey = "com.ensembles.pcloud.client"
private let supabaseKey = "com.ensembles.supabase.example.supabase.co"

/// The bytes that 3.2.4 and earlier wrote. A literal, so a change of format shows here.
private let tokenJSON = Data(#"{"accessToken":"at","refreshToken":"rt","expiresAt":4000000000}"#.utf8)
private let pCloudJSON = Data(#"{"accessToken":"at","apiHostname":"eapi.pcloud.com"}"#.utf8)
private let supabaseJSON = Data(#"{"accessToken":"at","refreshToken":"rt","expiresAt":4000000000,"userID":"user-1","email":"u@e.com"}"#.utf8)

@Suite("CredentialStorageTests")
struct CredentialStorageTests {

    private struct Token: Codable, Equatable, Sendable { var value: String }

    private func holder(_ storage: TestStorage) -> CredentialHolder<Token> {
        CredentialHolder(storage: storage, key: "k")
    }
    private func json(_ value: String) -> Data { Data(#"{"value":"\#(value)"}"#.utf8) }

    // MARK: - Authenticators

    private func google(_ storage: TestStorage) -> GoogleDriveAuthenticator {
        .init(configuration: .init(clientID: "client", redirectURI: "a:/b"), credentialStorage: storage)
    }
    private func oneDrive(_ storage: TestStorage) -> OneDriveAuthenticator {
        .init(configuration: .init(clientID: "client", redirectURI: "a:/b"), credentialStorage: storage)
    }
    private func pCloud(_ storage: TestStorage) -> PCloudAuthenticator {
        .init(configuration: .init(clientID: "client", redirectURI: "a:/b"), credentialStorage: storage)
    }
    private func supabase(_ storage: TestStorage) -> SupabaseAuthenticator {
        .init(configuration: .init(projectURL: URL(string: "https://example.supabase.co")!, anonKey: "k"), credentialStorage: storage)
    }
    private func fullStorage() -> TestStorage {
        let storage = TestStorage()
        storage.items = [googleKey: tokenJSON, oneDriveKey: tokenJSON, pCloudKey: pCloudJSON, supabaseKey: supabaseJSON]
        return storage
    }

    @Test("Every authenticator reads what 3.2.4 stored, and deletes it on sign-out")
    func readsStoredSignIn() async throws {
        let storage = fullStorage()
        let g = google(storage), o = oneDrive(storage), p = pCloud(storage), s = supabase(storage)
        #expect(try await g.validAccessToken() == "at")
        #expect(try await o.validAccessToken() == "at")
        #expect(try await p.validAccessToken() == "at")
        #expect(p.apiBaseURL.host == "eapi.pcloud.com")
        #expect(try await s.validAccessToken() == "at")
        #expect(await s.userID == "user-1")

        g.deauthorize(); #expect(storage.items[googleKey] == nil)
        o.deauthorize(); #expect(storage.items[oneDriveKey] == nil)
        p.deauthorize(); #expect(storage.items[pCloudKey] == nil)
        await s.deauthorize()
        #expect(storage.items.isEmpty)
    }

    @Test("No sign-in: not authorized, and no error from the check")
    func notSignedIn() async throws {
        let storage = TestStorage()
        let g = google(storage), o = oneDrive(storage), p = pCloud(storage), s = supabase(storage)
        #expect(try g.checkAuthorization() == false)
        #expect(try o.checkAuthorization() == false)
        #expect(try p.checkAuthorization() == false)
        #expect(try await s.checkAuthorization() == false)
        await #expect(throws: EnsembleError.authenticationFailure) { try await g.validAccessToken() }
        await #expect(throws: EnsembleError.authenticationFailure) { try await o.validAccessToken() }
        await #expect(throws: EnsembleError.authenticationFailure) { try await p.validAccessToken() }
        await #expect(throws: EnsembleError.authenticationFailure) { try await s.validAccessToken() }
    }

    @Test("Unreadable sign-in: the storage's error, and all is well after the unlock")
    func unreadableThenReadable() async throws {
        let storage = fullStorage()
        storage.loadError = StorageLocked()
        let g = google(storage), o = oneDrive(storage), p = pCloud(storage), s = supabase(storage)
        #expect(!g.isAuthorized && !o.isAuthorized && !p.isAuthorized)
        #expect(await !s.isAuthorized)
        #expect(throws: StorageLocked.self) { try g.checkAuthorization() }
        #expect(throws: StorageLocked.self) { try o.checkAuthorization() }
        #expect(throws: StorageLocked.self) { try p.checkAuthorization() }
        await #expect(throws: StorageLocked.self) { try await s.checkAuthorization() }
        await #expect(throws: StorageLocked.self) { try await g.validAccessToken() }
        await #expect(throws: StorageLocked.self) { try await o.validAccessToken() }
        await #expect(throws: StorageLocked.self) { try await p.validAccessToken() }
        await #expect(throws: StorageLocked.self) { try await s.validAccessToken() }

        storage.loadError = nil
        #expect(try await g.validAccessToken() == "at")
        #expect(try await o.validAccessToken() == "at")
        #expect(try await p.validAccessToken() == "at")
        #expect(try await s.validAccessToken() == "at")
        #expect(storage.writes == 0)
    }

    @Test("A pCloud file system made while the storage was locked uses the EU server later")
    func pCloudServerFollowsSignIn() {
        let storage = fullStorage()
        storage.loadError = StorageLocked()
        let fileSystem = PCloudCloudFileSystem(authenticator: pCloud(storage))
        #expect(fileSystem.apiBaseURL.host == "api.pcloud.com")
        storage.loadError = nil
        #expect(fileSystem.apiBaseURL.host == "eapi.pcloud.com")
    }

    @Test("Supabase paths report the storage's error, not a missing sign-in")
    func supabasePathWhileUnreadable() async throws {
        let storage = fullStorage()
        storage.loadError = StorageLocked()
        let fileSystem = SupabaseCloudFileSystem(
            configuration: .init(projectURL: URL(string: "https://example.supabase.co")!, anonKey: "k", bucket: "b"),
            authenticator: supabase(storage)
        )
        await #expect(throws: StorageLocked.self) { try await fileSystem._cloudKey(for: "a") }
        storage.loadError = nil
        #expect(try await fileSystem._cloudKey(for: "a") == "user-1/a")
    }

    @Test("A Supabase sign-in goes to the app's storage")
    func supabaseSaves() async throws {
        let storage = TestStorage()
        let auth = supabase(storage)
        try await auth.acceptTokenResponse(data: Data(#"{"access_token":"new","refresh_token":"r","expires_in":3600,"user":{"id":"user-2"}}"#.utf8))
        #expect(storage.items.keys.sorted() == [supabaseKey])
        #expect(await supabase(storage).userID == "user-2")
    }

    // MARK: - Holder

    @Test("After a refusal only checkCredential reads again")
    func refusalIsNotRetried() throws {
        for status in [errSecUserCanceled, errSecAuthFailed] {
            let storage = TestStorage()
            storage.items["k"] = json("a")
            storage.loadError = KeychainError(status: status)
            let holder = holder(storage)
            #expect(storage.loads == 1)
            #expect(holder.credential == nil)
            #expect(throws: KeychainError(status: status)) { try holder.requireCredential() }
            #expect(storage.loads == 1)

            storage.loadError = nil
            #expect(try holder.checkCredential() == Token(value: "a"))
            #expect(storage.loads == 2)
        }
    }

    @Test("A locked Keychain is read again")
    func lockedIsRetried() throws {
        let storage = TestStorage()
        storage.items["k"] = json("a")
        storage.loadError = KeychainError(status: errSecInteractionNotAllowed)
        let holder = holder(storage)
        #expect(holder.credential == nil)
        storage.loadError = nil
        #expect(holder.credential == Token(value: "a"))
        #expect(holder.credential == Token(value: "a"))
        #expect(storage.loads == 3)
    }

    @Test("A new sign-in wins over an unreadable one")
    func signInWhileUnreadable() throws {
        let storage = TestStorage()
        storage.items["k"] = json("old")
        storage.loadError = StorageLocked()
        let holder = holder(storage)
        holder.set(Token(value: "new"))
        storage.loadError = nil
        #expect(try holder.requireCredential() == Token(value: "new"))
        #expect(storage.items["k"] == json("new"))
    }

    @Test("A sign-out while unreadable stays a sign-out")
    func signOutWhileUnreadable() throws {
        let storage = TestStorage()
        storage.items["k"] = json("old")
        storage.loadError = StorageLocked()
        let holder = holder(storage)
        holder.clear()
        storage.loadError = nil
        #expect(try holder.checkCredential() == nil)
        #expect(storage.items["k"] == nil)
    }

    @Test("A failed save keeps the sign-in in memory and is done later")
    func failedSaveIsRetried() throws {
        let storage = TestStorage()
        storage.items["k"] = json("old")
        let holder = holder(storage)
        storage.writeError = StorageLocked()
        holder.set(Token(value: "new"))
        #expect(try holder.requireCredential() == Token(value: "new"))
        #expect(storage.items["k"] == json("old"))

        storage.writeError = nil
        #expect(try holder.requireCredential() == Token(value: "new"))
        #expect(storage.items["k"] == json("new"))
        let writes = storage.writes
        _ = try holder.requireCredential()
        #expect(storage.writes == writes)
    }

    @Test("A failed delete is done later, and the user stays signed out")
    func failedDeleteIsRetried() throws {
        let storage = TestStorage()
        storage.items["k"] = json("old")
        let holder = holder(storage)
        storage.writeError = StorageLocked()
        holder.clear()
        #expect(try holder.checkCredential() == nil)
        storage.writeError = nil
        #expect(throws: EnsembleError.authenticationFailure) { try holder.requireCredential() }
        #expect(storage.items["k"] == nil)
    }

    @Test("After a sign-out, asking about the sign-in also finishes a failed delete")
    func failedDeleteIsRetriedByTheGetters() throws {
        for ask in [{ (h: CredentialHolder<Token>) in _ = h.credential }, { _ = try? $0.checkCredential() }] {
            let storage = TestStorage()
            storage.items["k"] = json("old")
            let holder = holder(storage)
            storage.writeError = StorageLocked()
            holder.clear()
            #expect(storage.items["k"] != nil)
            storage.writeError = nil
            ask(holder)
            #expect(storage.items["k"] == nil)
        }
    }

    @Test("A refused delete is done by checkCredential, not by itself")
    func refusedDelete() throws {
        let storage = TestStorage()
        storage.items["k"] = json("old")
        let holder = holder(storage)
        storage.writeError = KeychainError(status: errSecUserCanceled)
        holder.clear()
        storage.writeError = nil
        _ = holder.credential
        #expect(storage.items["k"] != nil)
        #expect(try holder.checkCredential() == nil)
        #expect(storage.items["k"] == nil)
    }

    @Test("A storage that calls the holder does not recurse")
    func reentrantStorage() {
        final class Reentrant: CredentialStorage, @unchecked Sendable {
            var calls = 0
            var use: () -> Void = {}
            private func fail() -> StorageLocked {
                calls += 1
                if calls < 50 { use() }
                return StorageLocked()
            }
            func loadCredential(forKey key: String) throws -> Data? { throw fail() }
            func saveCredential(_ data: Data, forKey key: String) throws { throw fail() }
            func deleteCredential(forKey key: String) throws { throw fail() }
        }
        let storage = Reentrant()
        let holder = CredentialHolder<Token>(storage: storage, key: "k")
        storage.use = { [unowned holder] in _ = holder.credential; _ = try? holder.checkCredential() }
        #expect(storage.calls == 1)
        _ = holder.credential
        #expect(storage.calls == 2)
        storage.use = { [unowned holder] in holder.clear(); _ = holder.credential }
        holder.set(Token(value: "a"))
        #expect(storage.calls == 3)
    }

    @Test("Concurrent use keeps memory and storage equal")
    func concurrentUse() async throws {
        let storage = TestStorage()
        let holder = holder(storage)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask { holder.set(Token(value: "\(i)")) }
                group.addTask { _ = holder.credential }
            }
        }
        let value = try holder.requireCredential().value
        #expect(storage.items["k"] == json(value))
    }

    @Test("A refused save is not tried again by itself")
    func refusedSaveIsNotRetried() throws {
        let storage = TestStorage()
        let holder = holder(storage)
        storage.writeError = KeychainError(status: errSecUserCanceled)
        holder.set(Token(value: "a"))
        _ = try holder.requireCredential()
        #expect(storage.writes == 1)
        storage.writeError = nil
        holder.set(Token(value: "b"))
        #expect(storage.items["k"] == json("b"))
    }

    @Test("Unknown bytes count as no sign-in and stay in the storage")
    func undecodable() throws {
        let storage = TestStorage()
        storage.items["k"] = Data("junk".utf8)
        let holder = holder(storage)
        #expect(try holder.checkCredential() == nil)
        #expect(storage.items["k"] == Data("junk".utf8))
        #expect(storage.loads == 1)
    }

    @Test("The log names no token and reports a failure once")
    func logging() {
        let lines = LogBox()
        LogCapture.$observer.withValue({ line, _ in lines.add(line) }) {
            let storage = TestStorage()
            storage.loadError = StorageLocked()
            let holder = holder(storage)
            for _ in 0..<5 { _ = holder.credential }
            #expect(lines.all.count == 1)
            storage.writeError = StorageLocked()
            holder.set(Token(value: "secret-token"))
            for _ in 0..<5 { _ = try? holder.requireCredential() }
            #expect(lines.all.count == 2)
            holder.clear()
            for _ in 0..<5 { _ = holder.credential }
            #expect(lines.all.count == 3)
            #expect(lines.all.last?.contains("could not be deleted") == true)
        }
        #expect(!lines.all.contains { $0.contains("secret-token") })
    }

    private final class LogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        var all: [String] { lock.withLock { lines } }
        func add(_ line: String) { lock.withLock { lines.append(line) } }
    }

    // MARK: - Keychain storage

    /// A Keychain in memory that uses the real status codes.
    private final class FakeKeychain: @unchecked Sendable {
        var item: Data?
        var updateStatus: OSStatus?
        var addStatus: OSStatus?
        var loadStatus: OSStatus?
        var addedByOther: Data?
        var deleteStatus: OSStatus?
        var deletes = 0
        var queries: [[String: Any]] = []

        var storage: KeychainCredentialStorage {
            KeychainCredentialStorage(operations: .init(
                load: { query in
                    self.queries.append(query)
                    if let status = self.loadStatus { return (status, nil) }
                    return self.item.map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
                },
                update: { query, values in
                    self.queries.append(query)
                    if let status = self.updateStatus { return status }
                    guard self.item != nil else { return errSecItemNotFound }
                    self.item = values[kSecValueData as String] as? Data
                    return errSecSuccess
                },
                add: { values in
                    self.queries.append(values)
                    if let status = self.addStatus { return status }
                    if let other = self.addedByOther { self.item = other }
                    guard self.item == nil else { return errSecDuplicateItem }
                    self.item = values[kSecValueData as String] as? Data
                    return errSecSuccess
                },
                delete: { query in
                    self.queries.append(query)
                    self.deletes += 1
                    if let status = self.deleteStatus { return status }
                    guard self.item != nil else { return errSecItemNotFound }
                    self.item = nil
                    return errSecSuccess
                }
            ))
        }
    }

    @Test("A save on a locked phone throws and keeps the old sign-in")
    func lockedSaveKeepsOldItem() throws {
        let keychain = FakeKeychain()
        keychain.item = json("old")
        keychain.updateStatus = errSecInteractionNotAllowed
        keychain.addStatus = errSecInteractionNotAllowed
        #expect(throws: KeychainError(status: errSecInteractionNotAllowed)) {
            try keychain.storage.saveCredential(json("new"), forKey: "k")
        }
        #expect(keychain.item == json("old"))
        #expect(keychain.deletes == 0)
    }

    @Test("A save adds, replaces, and wins when another process adds first")
    func saves() throws {
        let keychain = FakeKeychain()
        try keychain.storage.saveCredential(json("1"), forKey: "k")
        #expect(keychain.item == json("1"))
        try keychain.storage.saveCredential(json("2"), forKey: "k")
        #expect(keychain.item == json("2"))

        let raced = FakeKeychain()
        raced.addedByOther = json("other")
        try raced.storage.saveCredential(json("mine"), forKey: "k")
        #expect(raced.item == json("mine"))
    }

    @Test("Only 'not found' means there is no sign-in")
    func loadErrors() throws {
        let keychain = FakeKeychain()
        #expect(try keychain.storage.loadCredential(forKey: "k") == nil)
        for status in [errSecInteractionNotAllowed, errSecUserCanceled, errSecAuthFailed, -34018] {
            keychain.loadStatus = status
            #expect(throws: KeychainError(status: status)) { try keychain.storage.loadCredential(forKey: "k") }
        }
    }

    @Test("The queries name exactly the item that 3.2.4 used")
    func queries() throws {
        let keychain = FakeKeychain()
        try keychain.storage.saveCredential(json("1"), forKey: "service")   // update, add
        _ = try keychain.storage.loadCredential(forKey: "service")
        try keychain.storage.deleteCredential(forKey: "service")
        #expect(keychain.queries.count == 4)
        for query in keychain.queries {
            var rest = query
            #expect(rest.removeValue(forKey: "class") as? String == "genp")
            #expect(rest.removeValue(forKey: "svce") as? String == "service")
            #expect(rest.removeValue(forKey: "acct") as? String == "credential")
            for key in [kSecValueData, kSecReturnData, kSecMatchLimit] { rest[key as String] = nil }
            #expect(rest.isEmpty)
        }
    }

    @Test("A delete that fails throws")
    func failedDeleteThrows() {
        let keychain = FakeKeychain()
        keychain.item = json("old")
        keychain.deleteStatus = errSecInvalidOwnerEdit
        #expect(throws: KeychainError(status: errSecInvalidOwnerEdit)) {
            try keychain.storage.deleteCredential(forKey: "k")
        }
    }

    @Test("An item written the way 3.2.4 did is read, replaced and deleted in the real Keychain")
    func readsRawItem() throws {
        let key = "com.ensembles.tests.storage.\(UUID().uuidString)"
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: key,
            kSecAttrAccount as String: "credential",
        ]
        defer { SecItemDelete(query as CFDictionary) }
        try #require(SecItemAdd(query.merging([kSecValueData as String: json("a")]) { $1 } as CFDictionary, nil) == errSecSuccess)
        let storage = KeychainCredentialStorage()
        #expect(try storage.loadCredential(forKey: key) == json("a"))
        try storage.saveCredential(json("b"), forKey: key)
        var result: AnyObject?
        #expect(SecItemCopyMatching(query.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result) == errSecSuccess)
        #expect(result as? Data == json("b"))
        try storage.deleteCredential(forKey: key)
        #expect(SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound)
    }

    @Test("The default storage and the old helper share one item in the real Keychain")
    func sharesItemWithOldHelper() throws {
        let key = "com.ensembles.tests.storage.\(UUID().uuidString)"
        let storage = KeychainCredentialStorage()
        let old = KeychainCredentialStore<Token>(service: key)
        defer { old.delete() }
        old.save(Token(value: "a"))
        #expect(try storage.loadCredential(forKey: key) == json("a"))
        try storage.saveCredential(json("b"), forKey: key)
        #expect(old.load() == Token(value: "b"))
        try storage.deleteCredential(forKey: key)
        try storage.deleteCredential(forKey: key)
        #expect(try storage.loadCredential(forKey: key) == nil)
    }

    @Test("The Keychain error keeps its code as an NSError")
    func errorBridging() {
        let error = KeychainError(status: errSecInteractionNotAllowed) as NSError
        #expect(error.domain == NSOSStatusErrorDomain)
        #expect(error.code == Int(errSecInteractionNotAllowed))
        #expect(error.localizedDescription.hasPrefix("The Keychain call failed: "))
        #expect(error.localizedDescription.hasSuffix("(OSStatus -25308)"))
    }
}
