import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory
import EnsemblesEncrypted
#if Zip
import EnsemblesZip
#endif

/// A wrapper must pass `setLocalStoreDirectory` on to the file system it wraps.
/// Without it a wrapped CloudKitFileSystem never learns where to keep its listing
/// cache, keeps none on disk, and fetches the whole zone again at every launch.
@Suite("Wrappers forward the cache directory")
struct WrapperCacheDirectoryForwardingTests {

    init() {
        EnsemblesLicense.activate("eyJlbWFpbCI6InRlc3RAZW5zZW1ibGVzLmRldiIsImV4cGlyZXMiOiIyMDk5LTEyLTMxIiwiaXNzdWVkIjoiMjAyNi0wMy0wNCIsInR5cGUiOiJzdWJzY3JpcHRpb24ifQ==.oizBZYgXZsGwctLUj6eDTABM5v7ZUBh7zANPCha3fySB1RvmGpifd0CUhDP+wzh++FQcBuYFQXILcJ60hzDs8w==")
    }

    @Test("EncryptedCloudFileSystem forwards setLocalStoreDirectory")
    func encryptedForwards() throws {
        let spy = StoreDirectorySpyFileSystem()
        let info = try #require(VaultInfo(password: "test"))
        let wrapper = EncryptedCloudFileSystem(cloudFileSystem: spy, vaultInfo: info)

        wrapper.setLocalStoreDirectory("/tmp/store-a", discardingExistingCache: false)
        wrapper.setLocalStoreDirectory("/tmp/store-b", discardingExistingCache: true)
        wrapper.setLocalStoreDirectory(nil, discardingExistingCache: false)

        #expect(spy.received == [
            .init(path: "/tmp/store-a", discarding: false),
            .init(path: "/tmp/store-b", discarding: true),
            .init(path: nil, discarding: false),
        ])
    }

    #if Zip
    @Test("ZipCloudFileSystem forwards setLocalStoreDirectory")
    func zipForwards() {
        let spy = StoreDirectorySpyFileSystem()
        let wrapper = ZipCloudFileSystem(cloudFileSystem: spy)

        wrapper.setLocalStoreDirectory("/tmp/store-a", discardingExistingCache: false)
        wrapper.setLocalStoreDirectory("/tmp/store-b", discardingExistingCache: true)
        wrapper.setLocalStoreDirectory(nil, discardingExistingCache: false)

        #expect(spy.received == [
            .init(path: "/tmp/store-a", discarding: false),
            .init(path: "/tmp/store-b", discarding: true),
            .init(path: nil, discarding: false),
        ])
    }

    @Test("Zip over Encrypted forwards setLocalStoreDirectory to the innermost file system")
    func nestedWrappersForward() throws {
        let spy = StoreDirectorySpyFileSystem()
        let info = try #require(VaultInfo(password: "test"))
        let wrapper = ZipCloudFileSystem(cloudFileSystem: EncryptedCloudFileSystem(cloudFileSystem: spy, vaultInfo: info))

        wrapper.setLocalStoreDirectory("/tmp/store-a", discardingExistingCache: false)

        #expect(spy.received == [.init(path: "/tmp/store-a", discarding: false)])
    }
    #endif
}

extension SyncTests {
/// The same through a real ensemble: the calls it makes itself must reach the file
/// system inside the wrapper.
@Suite("Wrapped file system learns the event store directory", .serialized)
@MainActor
struct WrappedStoreDirectoryTests {

    @Test("An ensemble on a wrapped file system binds the cache at init, and discards it at attach and detach")
    func ensembleReachesWrappedFileSystem() async throws {
        EnsemblesLicense.activate("eyJlbWFpbCI6InRlc3RAZW5zZW1ibGVzLmRldiIsImV4cGlyZXMiOiIyMDk5LTEyLTMxIiwiaXNzdWVkIjoiMjAyNi0wMy0wNCIsInR5cGUiOiJzdWJzY3JpcHRpb24ifQ==.oizBZYgXZsGwctLUj6eDTABM5v7ZUBh7zANPCha3fySB1RvmGpifd0CUhDP+wzh++FQcBuYFQXILcJ60hzDs8w==")
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("CDEWrappedStoreDirectory_\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        let modelURL = try #require(Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd"))
        let model = try #require(TestModelCache.model(for: modelURL))
        let storeURL = URL(fileURLWithPath: (root as NSString).appendingPathComponent("store.sql"))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: nil)
        defer { try? coordinator.remove(store) }

        let spy = StoreDirectorySpyFileSystem()
        let vaultInfo = try #require(VaultInfo(password: "test"))
        let delegate = StubGlobalIDDelegate()
        let ensemble = try #require(CoreDataEnsemble(
            ensembleIdentifier: "com.ensembles.wrappedstoredirectory",
            persistentStoreURL: storeURL,
            persistentStoreOptions: nil,
            managedObjectModelURL: modelURL,
            managedObjectModel: model,
            cloudFileSystem: EncryptedCloudFileSystem(cloudFileSystem: spy, vaultInfo: vaultInfo),
            localDataRootDirectoryURL: URL(fileURLWithPath: (root as NSString).appendingPathComponent("eventData"))
        ))
        ensemble.delegate = delegate
        defer { ensemble.dismantle() }

        let directory = ensemble.eventStore.pathToEventStoreRootDirectory
        #expect(spy.received == [.init(path: directory, discarding: false)])

        let beforeAttach = spy.received.count
        try await ensemble.attachPersistentStore()
        #expect(spy.received.dropFirst(beforeAttach).contains(.init(path: directory, discarding: true)))

        let beforeDetach = spy.received.count
        try await ensemble.detachPersistentStore()
        #expect(spy.received.dropFirst(beforeDetach).contains(.init(path: directory, discarding: true)))
    }
}
}

/// Delegates to `MemoryCloudFileSystem` and records every `setLocalStoreDirectory` call.
final class StoreDirectorySpyFileSystem: CloudFileSystem, CloudFileSystemSetup, @unchecked Sendable {
    struct Call: Equatable {
        let path: String?
        let discarding: Bool
    }

    private let inner = MemoryCloudFileSystem()
    private let lock = NSLock()
    private var calls: [Call] = []

    var received: [Call] { lock.withLock { calls } }

    var isConnected: Bool { true }
    func connect() async throws { try await inner.connect() }
    func fetchUserIdentity() async throws -> sending (any NSObjectProtocol & NSCoding & NSCopying)? { try await inner.fetchUserIdentity() }
    func fileExists(atPath path: String) async throws -> FileExistence { try await inner.fileExists(atPath: path) }
    func createDirectory(atPath path: String) async throws { try await inner.createDirectory(atPath: path) }
    func contentsOfDirectory(atPath path: String) async throws -> [any CloudItem] { try await inner.contentsOfDirectory(atPath: path) }
    func removeItem(atPath path: String) async throws { try await inner.removeItem(atPath: path) }
    func uploadLocalFile(atPath localPath: String, toPath remotePath: String) async throws { try await inner.uploadLocalFile(atPath: localPath, toPath: remotePath) }
    func downloadFile(atPath remotePath: String, toLocalFile localPath: String) async throws { try await inner.downloadFile(atPath: remotePath, toLocalFile: localPath) }

    func performInitialPreparation() async throws {}
    func primeForActivity() async throws {}
    func directoryExists(atPath path: String) async throws -> Bool {
        let existence = try await fileExists(atPath: path)
        return existence.exists && existence.isDirectory
    }
    func repairEnsembleDirectory(atPath path: String) async throws {}

    func setLocalStoreDirectory(_ path: String?, discardingExistingCache: Bool) {
        lock.withLock { calls.append(Call(path: path, discarding: discardingExistingCache)) }
    }
}
