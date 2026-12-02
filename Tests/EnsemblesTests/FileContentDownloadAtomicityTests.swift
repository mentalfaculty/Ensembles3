import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory

// A file-content download (mergeFileContent, alwaysMergeFileContent, and the old
// root location) must never leave a partial file at its final path. The merge
// treats any file in the local directory as present, so a partial file left by a
// kill mid-write would never be downloaded again and the app would read it as
// complete. Downloads go to a staging file and are moved into place; the final
// path stays exactly <local directory>/<file name>, as in every earlier version.

/// Forwards to a MemoryCloudFileSystem. Can cut a download off part way (writing
/// half the bytes to the destination, as a non-atomic backend killed mid-write
/// would, then throwing), or write a file at a path while a download runs.
final class InterruptingDownloadFileSystem: CloudFileSystem, @unchecked Sendable {
    let inner = MemoryCloudFileSystem()
    private let lock = NSLock()
    private var _cutOffNames: Set<String> = []
    private var _writeDuringDownload: (path: String, data: Data)?
    private var _downloadDestinations: [String] = []

    func cutOffNextDownload(ofFileNamed name: String) { lock.withLock { _ = _cutOffNames.insert(name) } }
    func writeDuringNextDownload(path: String, data: Data) { lock.withLock { _writeDuringDownload = (path, data) } }
    var downloadDestinations: [String] { lock.withLock { _downloadDestinations } }

    var isConnected: Bool { true }
    func connect() async throws {}
    func fetchUserIdentity() async throws -> sending (any NSObjectProtocol & NSCoding & NSCopying)? { "identity" as NSString }
    func fileExists(atPath path: String) async throws -> FileExistence { try await inner.fileExists(atPath: path) }
    func createDirectory(atPath path: String) async throws { try await inner.createDirectory(atPath: path) }
    func contentsOfDirectory(atPath path: String) async throws -> [any CloudItem] { try await inner.contentsOfDirectory(atPath: path) }
    func removeItem(atPath path: String) async throws { try await inner.removeItem(atPath: path) }
    func uploadLocalFile(atPath localPath: String, toPath remotePath: String) async throws {
        try await inner.uploadLocalFile(atPath: localPath, toPath: remotePath)
    }

    func downloadFile(atPath remotePath: String, toLocalFile localPath: String) async throws {
        let name = (remotePath as NSString).lastPathComponent
        let (cutOff, sideWrite): (Bool, (path: String, data: Data)?) = lock.withLock {
            _downloadDestinations.append(localPath)
            let cut = _cutOffNames.remove(name) != nil
            let write = _writeDuringDownload
            _writeDuringDownload = nil
            return (cut, write)
        }
        if let sideWrite { try sideWrite.data.write(to: URL(fileURLWithPath: sideWrite.path)) }
        if cutOff {
            let scratch = NSTemporaryDirectory() + UUID().uuidString
            try await inner.downloadFile(atPath: remotePath, toLocalFile: scratch)
            let full = try Data(contentsOf: URL(fileURLWithPath: scratch))
            try? FileManager.default.removeItem(atPath: scratch)
            try full.prefix(full.count / 2).write(to: URL(fileURLWithPath: localPath))
            throw EnsembleError.serverError
        }
        try await inner.downloadFile(atPath: remotePath, toLocalFile: localPath)
    }
}

@Suite("FileContentDownloadAtomicity", .serialized)
@MainActor
struct FileContentDownloadAtomicityTests {

    private let rootDir: String
    private let context: NSManagedObjectContext
    private let cloud = InterruptingDownloadFileSystem()
    private let delegate = StubGlobalIDDelegate()

    init() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("CDEFileContentAtomic_\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        rootDir = root
        let modelURL = Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd")!
        let model = TestModelCache.model(for: modelURL)!
        let psc = NSPersistentStoreCoordinator(managedObjectModel: model)
        let url = URL(fileURLWithPath: (root as NSString).appendingPathComponent("store.sql"))
        try psc.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url, options: nil)
        let ctx = NSManagedObjectContext(.mainQueue)
        ctx.persistentStoreCoordinator = psc
        context = ctx
    }

    private var storeURL: URL { URL(fileURLWithPath: (rootDir as NSString).appendingPathComponent("store.sql")) }

    private func makeEnsemble(identifier: String) -> CoreDataEnsemble {
        let modelURL = Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd")!
        let ens = CoreDataEnsemble(
            ensembleIdentifier: identifier,
            persistentStoreURL: storeURL,
            persistentStoreOptions: nil,
            managedObjectModelURL: modelURL,
            managedObjectModel: TestModelCache.model(for: modelURL)!,
            cloudFileSystem: cloud,
            localDataRootDirectoryURL: URL(fileURLWithPath: (rootDir as NSString).appendingPathComponent("eventData"))
        )!
        ens.delegate = delegate
        return ens
    }

    private func tearDown(_ ensemble: CoreDataEnsemble) {
        ensemble.dismantle()
        context.performAndWait {
            context.reset()
            if let store = context.persistentStoreCoordinator?.persistentStores.first {
                try? context.persistentStoreCoordinator?.remove(store)
            }
        }
        try? FileManager.default.removeItem(atPath: rootDir)
    }

    private func makeLocalDirectory(_ name: String) throws -> String {
        let dir = (rootDir as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int, seed: UInt8) -> Data {
        Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    private func contents(of dir: String) -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
    }

    @Test("A download cut off mid-write leaves no file at the final path, and the next sync fetches it whole")
    func cutOffDownloadLeavesNothingAndRetries() async throws {
        let ensemble = makeEnsemble(identifier: "atomicmedia")
        defer { tearDown(ensemble) }
        let localDir = try makeLocalDirectory("media")
        let data = payload(100_000, seed: 7)
        try await cloud.createDirectory(atPath: "/atomicmedia")
        try await cloud.createDirectory(atPath: "/atomicmedia/files")
        try await cloud.createDirectory(atPath: "/atomicmedia/files/media")
        await cloud.inner.createFile(atPath: "/atomicmedia/files/media/photo.jpg", data: data)

        try await ensemble.attachPersistentStore()
        ensemble.alwaysMergeFileContent(inLocalDirectory: localDir, withCloudDirectory: "media")

        cloud.cutOffNextDownload(ofFileNamed: "photo.jpg")
        await #expect(throws: (any Error).self) { try await ensemble.sync() }

        #expect(contents(of: localDir).isEmpty, "the app's directory holds \(contents(of: localDir)) after a cut-off download")
        #expect(!cloud.downloadDestinations.contains(localDir + "/photo.jpg"), "a backend wrote straight to the final path")

        try await ensemble.sync()
        let final = (localDir as NSString).appendingPathComponent("photo.jpg")
        #expect(try Data(contentsOf: URL(fileURLWithPath: final)) == data)
        #expect(contents(of: localDir) == ["photo.jpg"])
    }

    @Test("A cut-off download from the old root location leaves no partial file, and the next sync fetches it")
    func cutOffLegacyDownloadLeavesNothing() async throws {
        let ensemble = makeEnsemble(identifier: "atomiclegacy")
        defer { tearDown(ensemble) }
        let localDir = try makeLocalDirectory("media")
        let data = payload(50_000, seed: 3)
        try await cloud.createDirectory(atPath: "/media")
        await cloud.inner.createFile(atPath: "/media/old.bin", data: data)

        try await ensemble.attachPersistentStore()
        ensemble.alwaysMergeFileContent(inLocalDirectory: localDir, withCloudDirectory: "media")
        cloud.cutOffNextDownload(ofFileNamed: "old.bin")
        try await ensemble.sync()  // old-location failures are logged, not thrown
        #expect(contents(of: localDir).isEmpty, "got \(contents(of: localDir))")

        try await ensemble.sync()
        #expect(try Data(contentsOf: URL(fileURLWithPath: localDir + "/old.bin")) == data)
    }

    @Test("Studies' setup: a MainStore ensemble with MainStore/files/MediaFiles keeps the same local and cloud paths")
    func studiesPathsAreUnchanged() async throws {
        // Studies 2 (Library.swift): ensemble "MainStore", registered with
        // alwaysMergeFileContent(inLocalDirectory: <root>/MediaData,
        // withCloudDirectory: "MainStore/files/MediaFiles").
        let ensemble = makeEnsemble(identifier: "MainStore")
        defer { tearDown(ensemble) }
        let mediaData = try makeLocalDirectory("MediaData")
        let remote = payload(20_000, seed: 1)
        try await cloud.createDirectory(atPath: "/MainStore")
        try await cloud.createDirectory(atPath: "/MainStore/files")
        try await cloud.createDirectory(atPath: "/MainStore/files/MediaFiles")
        await cloud.inner.createFile(atPath: "/MainStore/files/MediaFiles/remote-image.jpg", data: remote)
        try Data([9, 9]).write(to: URL(fileURLWithPath: mediaData + "/local-image.jpg"))

        try await ensemble.attachPersistentStore()
        ensemble.alwaysMergeFileContent(inLocalDirectory: mediaData, withCloudDirectory: "MainStore/files/MediaFiles")
        try await ensemble.sync()

        #expect(contents(of: mediaData) == ["remote-image.jpg", "local-image.jpg"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: mediaData + "/remote-image.jpg")) == remote)
        #expect(try await cloud.fileExists(atPath: "/MainStore/files/MediaFiles/local-image.jpg").exists)
        #expect(!(try await cloud.fileExists(atPath: "/MainStore/files/MainStore/files/MediaFiles/local-image.jpg").exists))
        // The staging file is never inside the app's directory.
        #expect(cloud.downloadDestinations.allSatisfy { !$0.hasPrefix(mediaData + "/") })
    }

    @Test("A file that appears at the final path during the download is replaced by the downloaded file")
    func existingFileIsReplaced() async throws {
        let ensemble = makeEnsemble(identifier: "atomicreplace")
        defer { tearDown(ensemble) }
        let localDir = try makeLocalDirectory("media")
        let data = payload(30_000, seed: 5)
        try await cloud.createDirectory(atPath: "/atomicreplace")
        try await cloud.createDirectory(atPath: "/atomicreplace/files")
        try await cloud.createDirectory(atPath: "/atomicreplace/files/media")
        await cloud.inner.createFile(atPath: "/atomicreplace/files/media/doc.pdf", data: data)

        try await ensemble.attachPersistentStore()
        cloud.writeDuringNextDownload(path: localDir + "/doc.pdf", data: Data([1, 2, 3]))
        try await ensemble.mergeFileContent(ofLocalDirectory: localDir, withCloudDirectory: "media")

        #expect(try Data(contentsOf: URL(fileURLWithPath: localDir + "/doc.pdf")) == data)
        #expect(contents(of: localDir) == ["doc.pdf"])
    }

    @Test("Staging files left by a killed run are removed by the next merge")
    func staleStagingFilesAreSwept() async throws {
        let ensemble = makeEnsemble(identifier: "atomicsweep")
        defer { tearDown(ensemble) }
        let localDir = try makeLocalDirectory("media")
        let staging = ensemble.fileContentDownloadStagingDirectory
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let stale = staging.appendingPathComponent("left-by-a-kill")
        try Data([0]).write(to: stale)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: stale.path)
        // A recent one may belong to another instance or process still downloading.
        let recent = staging.appendingPathComponent("in-use-elsewhere")
        try Data([0]).write(to: recent)

        try await ensemble.mergeFileContent(ofLocalDirectory: localDir, withCloudDirectory: "media")
        #expect(contents(of: staging.path) == ["in-use-elsewhere"], "staging files: \(contents(of: staging.path))")
    }

    @Test("On another volume, the system staging folder is used and a cut-off download still leaves nothing")
    func otherVolumeFallbackIsAtomic() async throws {
        let ensemble = makeEnsemble(identifier: "atomicvolume")
        defer { tearDown(ensemble) }
        ensemble.fileContentStagingOverride = .otherVolume
        let localDir = try makeLocalDirectory("media")
        let data = payload(40_000, seed: 9)
        try await cloud.createDirectory(atPath: "/atomicvolume")
        try await cloud.createDirectory(atPath: "/atomicvolume/files")
        try await cloud.createDirectory(atPath: "/atomicvolume/files/media")
        await cloud.inner.createFile(atPath: "/atomicvolume/files/media/clip.mov", data: data)

        cloud.cutOffNextDownload(ofFileNamed: "clip.mov")
        await #expect(throws: (any Error).self) {
            try await ensemble.mergeFileContent(ofLocalDirectory: localDir, withCloudDirectory: "media")
        }
        #expect(contents(of: localDir).isEmpty, "got \(contents(of: localDir))")
        #expect(!cloud.downloadDestinations.contains { $0.hasPrefix(ensemble.fileContentDownloadStagingDirectory.path) })

        try await ensemble.mergeFileContent(ofLocalDirectory: localDir, withCloudDirectory: "media")
        #expect(try Data(contentsOf: URL(fileURLWithPath: localDir + "/clip.mov")) == data)
        #expect(contents(of: localDir) == ["clip.mov"])
    }

    @Test("With no staging folder available, the file is downloaded directly, as before, instead of failing")
    func noStagingFallsBackToDirectDownload() async throws {
        let ensemble = makeEnsemble(identifier: "atomicdirect")
        defer { tearDown(ensemble) }
        ensemble.fileContentStagingOverride = .noStagingAvailable
        let localDir = try makeLocalDirectory("media")
        let data = payload(10_000, seed: 2)
        try await cloud.createDirectory(atPath: "/atomicdirect")
        try await cloud.createDirectory(atPath: "/atomicdirect/files")
        try await cloud.createDirectory(atPath: "/atomicdirect/files/media")
        await cloud.inner.createFile(atPath: "/atomicdirect/files/media/note.txt", data: data)

        try await ensemble.mergeFileContent(ofLocalDirectory: localDir, withCloudDirectory: "media")
        #expect(cloud.downloadDestinations == [localDir + "/note.txt"])
        #expect(try Data(contentsOf: URL(fileURLWithPath: localDir + "/note.txt")) == data)
    }
}
