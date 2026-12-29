import Testing
import Foundation
import Ensembles
import EnsemblesEncrypted
import EnsemblesLocalFile
import EnsemblesMemory

@Suite("UnreadableVaults")
struct UnreadableVaultsTests {

    enum Backend: CaseIterable { case local, memory }

    private let mine = VaultInfo(password: "mine")!
    private let old = VaultInfo(password: "old")!
    private let other = VaultInfo(password: "other")!

    private func withBackend(_ backend: Backend, _ body: (any CloudFileSystem) async throws -> Void) async throws {
        switch backend {
        case .memory:
            try await body(MemoryCloudFileSystem())
        case .local:
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("UnreadableVaults_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try await body(LocalCloudFileSystem(rootDirectory: root.path))
        }
    }

    @Test("Finds only the vaults that no given password can read", arguments: Backend.allCases)
    func findsUnknownVaults(backend: Backend) async throws {
        try await withBackend(backend) { inner in
            for vault in [mine, old, other] { try await inner.createDirectory(atPath: vault.passwordDependentPath) }
            for name in ["MyEnsemble", "Vault_photos", "Vault_abc", "VAULT_0123456789-notes"] {
                try await inner.createDirectory(atPath: "/" + name)
            }
            let encrypted = EncryptedCloudFileSystem(cloudFileSystem: inner, vaultInfo: mine)

            // A known vault must never be in the list: an app may delete what it gets here.
            #expect(try await encrypted.unreadableVaults(for: [mine, old]) == [other])
            #expect(try await Set(encrypted.unreadableVaults(for: [mine])) == [old, other])
            #expect(try await encrypted.unreadableVaults(for: [mine, old, other]).isEmpty)
        }
    }

    @Test("A vault from the list can be deleted, and the others stay", arguments: Backend.allCases)
    func deletesUnreadableVault(backend: Backend) async throws {
        try await withBackend(backend) { inner in
            for vault in [mine, other] { try await inner.createDirectory(atPath: vault.passwordDependentPath) }
            let encrypted = EncryptedCloudFileSystem(cloudFileSystem: inner, vaultInfo: mine)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try Data("content".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            for vault in [mine, other] {
                try await inner.uploadLocalFile(atPath: file.path, toPath: vault.passwordDependentPath + "/a.cdecrypt")
            }

            let unreadable = try await encrypted.unreadableVaults(for: [mine])
            try #require(unreadable.count == 1)
            try await encrypted.deleteVault(unreadable[0])

            #expect(try await inner.fileExists(atPath: other.passwordDependentPath).exists == false)
            #expect(try await inner.fileExists(atPath: mine.passwordDependentPath + "/a.cdecrypt").exists)
        }
    }

    /// How the backends give a folder in the root: WebDAV and S3 with a slash, the local
    /// one without, Supabase behind the user's folder, Dropbox in lower case.
    @Test("The way a backend writes the path does not matter",
          arguments: ["/%@", "%@", "user-id/%@", "/apps/root/%@", "lowercased"])
    func pathStyles(style: String) async throws {
        let items: [any CloudItem] = [mine, other].map { vault in
            let name = String(vault.passwordDependentPath.dropFirst())
            let path = style == "lowercased" ? "/" + name.lowercased() : String(format: style, name)
            return CloudDirectory(path: path, name: name)
        }
        let encrypted = EncryptedCloudFileSystem(cloudFileSystem: RootListing(items: items), vaultInfo: mine)
        #expect(try await encrypted.unreadableVaults(for: [mine]) == [other])
    }
}

/// Gives a fixed listing of the root.
private final class RootListing: CloudFileSystem, Sendable {
    let items: [any CloudItem]
    init(items: [any CloudItem]) { self.items = items }

    var isConnected: Bool { true }
    func connect() async throws {}
    func fetchUserIdentity() async throws -> sending (any NSObjectProtocol & NSCoding & NSCopying)? { nil }
    func fileExists(atPath path: String) async throws -> FileExistence { FileExistence(exists: false, isDirectory: false) }
    func createDirectory(atPath path: String) async throws {}
    func contentsOfDirectory(atPath path: String) async throws -> [any CloudItem] { items }
    func removeItem(atPath path: String) async throws {}
    func uploadLocalFile(atPath localPath: String, toPath remotePath: String) async throws {}
    func downloadFile(atPath remotePath: String, toLocalFile localPath: String) async throws {}
}
