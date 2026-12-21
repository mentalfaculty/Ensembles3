import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory

/// A cloud file system is called one call at a time. Backends keep in-memory state
/// (folder ID caches, listing caches) with no lock of their own and rely on that.
/// Up to 3.2.1 `CloudManager.snapshotRemoteFiles` listed three directories at once,
/// and the Google Drive backend crashed writing its ID cache from two of them
/// (Massimo, 2026-12-20).
@Suite("OverlappingCloudCallTests", .serialized)
struct OverlappingCloudCallTests {

    @Test("Snapshotting the cloud lists one directory at a time")
    func snapshotListsOneDirectoryAtATime() async throws {
        let setup = try TestEventStoreSetup(loadTestModel: true)
        let fs = OverlapSpyFileSystem()
        let cloudManager = CloudManager(eventStore: setup.eventStore, cloudFileSystem: fs, managedObjectModel: setup.testModel!)
        try await cloudManager.createRemoteDirectoryStructure()

        try await cloudManager.snapshotRemoteFiles()

        #expect(fs.listingCount == 3, "the snapshot lists baselines, events and data")
        #expect(fs.maximumOverlap == 1, "no two cloud calls may run at the same time")
    }

    @Test("The overlap spy sees calls that do run at the same time")
    func spySeesOverlap() async throws {
        // Control: without it, a spy that never counts overlap would make the test above pass.
        let fs = OverlapSpyFileSystem()
        try await fs.createDirectory(atPath: "/a")
        try await fs.createDirectory(atPath: "/b")
        async let a = fs.contentsOfDirectory(atPath: "/a")
        async let b = fs.contentsOfDirectory(atPath: "/b")
        _ = try await (a, b)
        #expect(fs.maximumOverlap == 2)
    }
}

/// Delegates to a `MemoryCloudFileSystem` and records the largest number of listing
/// calls that were in progress at once. Each listing waits a little, so two calls
/// started together overlap for sure.
final class OverlapSpyFileSystem: CloudFileSystem, @unchecked Sendable {
    let inner = MemoryCloudFileSystem()
    private let lock = NSLock()
    private var inProgress = 0
    private(set) var maximumOverlap = 0
    private(set) var listingCount = 0

    var isConnected: Bool { true }

    func fetchUserIdentity() async throws -> sending (any NSObjectProtocol & NSCoding & NSCopying)? {
        try await inner.fetchUserIdentity()
    }

    func connect() async throws { try await inner.connect() }

    func fileExists(atPath path: String) async throws -> FileExistence {
        try await inner.fileExists(atPath: path)
    }

    func createDirectory(atPath path: String) async throws {
        try await inner.createDirectory(atPath: path)
    }

    func contentsOfDirectory(atPath path: String) async throws -> [any CloudItem] {
        begin()
        defer { end() }
        try await Task.sleep(nanoseconds: 50_000_000)
        return try await inner.contentsOfDirectory(atPath: path)
    }

    func removeItem(atPath path: String) async throws {
        try await inner.removeItem(atPath: path)
    }

    func uploadLocalFile(atPath localPath: String, toPath remotePath: String) async throws {
        try await inner.uploadLocalFile(atPath: localPath, toPath: remotePath)
    }

    func downloadFile(atPath remotePath: String, toLocalFile localPath: String) async throws {
        try await inner.downloadFile(atPath: remotePath, toLocalFile: localPath)
    }

    private func begin() {
        lock.lock()
        inProgress += 1
        listingCount += 1
        maximumOverlap = max(maximumOverlap, inProgress)
        lock.unlock()
    }

    private func end() {
        lock.lock()
        inProgress -= 1
        lock.unlock()
    }
}
