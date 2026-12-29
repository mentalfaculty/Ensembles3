import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesLocalFile
import EnsemblesMemory
import EnsemblesEncrypted

// A sync ends by removing the cloud files that this device's event store no longer
// holds. That is right only because the device's own baseline, which holds the content
// of those files, is in the cloud. Before this fix (and in Ensembles 2) the removal ran
// also when that baseline was not uploaded:
//
// - with `.suppressCloudFileDeposition`, which skips the upload, and
// - after an upload whose files could not be prepared (a full disk): the error was
//   logged, and the sync went on.
//
// The cloud was then left with no baseline. A new device got no objects and no error.

/// A `LocalCloudFileSystem` that tests can watch and stop.
private final class WatchedFileSystem: CloudFileSystem, @unchecked Sendable {
    struct Stopped: Error {}

    let inner: LocalCloudFileSystem
    let root: String
    /// Called before each upload, with the remote path. A throw refuses the upload.
    var beforeUpload: ((String) throws -> Void)?
    /// Called before each removal. A throw refuses it.
    var beforeRemoval: ((String) throws -> Void)?
    /// Called for each confirmed existence check. A throw is a server that does not answer.
    var beforeConfirmation: ((String) throws -> Void)?
    /// Called after each upload and each removal.
    var afterWrite: (() -> Void)?

    init(root: String) {
        self.root = root
        inner = LocalCloudFileSystem(rootDirectory: root)
    }

    var isConnected: Bool { true }
    func connect() async throws { try await inner.connect() }
    func fetchUserIdentity() async throws -> sending (any NSObjectProtocol & NSCoding & NSCopying)? { try await inner.fetchUserIdentity() }
    func fileExists(atPath path: String) async throws -> FileExistence { try await inner.fileExists(atPath: path) }
    func createDirectory(atPath path: String) async throws { try await inner.createDirectory(atPath: path) }
    func contentsOfDirectory(atPath path: String) async throws -> [any CloudItem] { try await inner.contentsOfDirectory(atPath: path) }
    func downloadFile(atPath remotePath: String, toLocalFile localPath: String) async throws { try await inner.downloadFile(atPath: remotePath, toLocalFile: localPath) }

    func confirmFileExists(atPath path: String) async throws -> FileExistence {
        try beforeConfirmation?(path)
        return try await inner.confirmFileExists(atPath: path)
    }

    func removeItem(atPath path: String) async throws {
        try beforeRemoval?(path)
        try await inner.removeItem(atPath: path)
        afterWrite?()
    }

    func uploadLocalFile(atPath localPath: String, toPath remotePath: String) async throws {
        try beforeUpload?(remotePath)
        try await inner.uploadLocalFile(atPath: localPath, toPath: remotePath)
        afterWrite?()
    }
}

/// Runs an action once, at the nth log line that contains a text, after `arm` was called.
/// The export has no hook, but each step of it logs a line.
private final class LogTrigger: @unchecked Sendable {
    private var text: String?
    private var remaining = 0
    private var action: (() -> Void)?
    private(set) var fired = false
    private(set) var warnings: [String] = []

    func arm(at text: String, occurrence: Int, action: @escaping () -> Void) {
        self.text = text
        remaining = occurrence
        self.action = action
        fired = false
    }

    func receive(_ line: String, _ level: LoggingLevel) {
        if level == .warning { warnings.append(line) }
        guard let text, !fired, line.contains(text) else { return }
        remaining -= 1
        if remaining == 0 {
            fired = true
            action?()
        }
    }
}

private final class NameDelegate: NSObject, CoreDataEnsembleDelegate, @unchecked Sendable {
    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, globalIdentifiersForManagedObjects objects: [NSManagedObject]) -> [String] {
        objects.map { ($0.value(forKey: "name") as? String) ?? $0.objectID.uriRepresentation().absoluteString }
    }
}

/// Two devices on one watched cloud folder, and the means to look at the cloud as a new device does.
private final class World: @unchecked Sendable {
    let mode: CompatibilityMode
    let stack: SyncTestStack
    let cloud1: WatchedFileSystem
    let cloud2: WatchedFileSystem
    let log = LogTrigger()
    let encrypted: Bool

    private static let vault = VaultInfo(password: "a test password")!
    private func wrap(_ cloud: any CloudFileSystem) -> any CloudFileSystem {
        encrypted ? EncryptedCloudFileSystem(cloudFileSystem: cloud, vaultInfo: Self.vault) : cloud
    }

    init(_ mode: CompatibilityMode, batchSizes: [String: Int]? = nil, encrypted: Bool = false) {
        self.mode = mode
        self.encrypted = encrypted
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("CDECleanUp_\(UUID().uuidString)")
        let cloudFolder = (root as NSString).appendingPathComponent("cloudfiles")
        let c1 = WatchedFileSystem(root: cloudFolder), c2 = WatchedFileSystem(root: cloudFolder)
        cloud1 = c1
        cloud2 = c2
        let log = self.log
        let systems: (any CloudFileSystem, any CloudFileSystem) = encrypted
            ? (EncryptedCloudFileSystem(cloudFileSystem: c1, vaultInfo: Self.vault), EncryptedCloudFileSystem(cloudFileSystem: c2, vaultInfo: Self.vault))
            : (c1, c2)
        // The ensembles must be made inside the capture for it to see their syncs.
        stack = LogCapture.$observer.withValue({ line, level in log.receive(line, level) }) {
            SyncTestStack(rootDirectory: root, batchSizes: batchSizes, cloudFileSystems: systems)
        }
        stack.ensemble1.compatibilityMode = mode
        stack.ensemble2.compatibilityMode = mode
    }

    func addParents(_ range: Range<Int>, data: Bool = false, in context: NSManagedObjectContext) {
        for i in range {
            let parent = stack.insertParent(name: "p\(i)", in: context)
            if data { parent.setValue(Data(repeating: UInt8(i + 1), count: 12_000), forKey: "data") }
        }
        stack.save(context)
    }

    // MARK: The cloud

    func files(_ folder: String) -> Set<String> {
        // The encrypted file system puts everything in a vault folder, and a suffix after "|" on each name.
        var root = stack.cloudRootDir
        if encrypted, let vault = stack.contentsOfDirectory(atPath: root).first(where: { $0.hasPrefix("VAULT_") }) { root += "/" + vault }
        let names = stack.contentsOfDirectory(atPath: "\(root)/\(stack.ensembleIdentifier)/\(folder)")
        return Set(names.map { encrypted ? String($0.prefix { $0 != "|" }) : $0 })
    }

    var baselines: Set<String> { files("baselines") }

    /// Every file of the cloud that belongs to the history.
    var history: Set<String> {
        ["baselines", "events", "data"].reduce(into: []) { all, folder in all.formUnion(files(folder).map { folder + "/" + $0 }) }
    }

    var wholeBaselineCount: Int {
        EventFileSet.eventFileSets(forFilenames: baselines, containingBaselines: true).filter { $0.hasAllParts }.count
    }

    var hasWholeBaseline: Bool { wholeBaselineCount > 0 }

    // MARK: The local folders

    func uploadFolder(_ eventDataRoot: String) -> String { "\(eventDataRoot)/transitcache/\(stack.ensembleIdentifier)/upload" }
    func temporaryFolder(_ eventDataRoot: String) -> String { "\(eventDataRoot)/\(stack.ensembleIdentifier)/tmp/EventMigrator" }
    func dataFolder(_ eventDataRoot: String) -> String { "\(eventDataRoot)/\(stack.ensembleIdentifier)/data" }

    func setMode(_ permissions: Int, _ folder: String) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder)
        } catch {
            Issue.record("Could not change the permissions of \(folder): \(error)")
        }
    }

    // MARK: A new device

    /// Attaches a new, empty device to the cloud (or to a copy of it), syncs it once, and
    /// returns the names of the parents it got. It works on a copy of the cloud, so that
    /// looking changes nothing.
    @MainActor func parentsOnNewDevice(cloudCopy: String? = nil) async throws -> Set<String> {
        let root = (stack.testRootDirectory as NSString).appendingPathComponent("new_\(UUID().uuidString)")
        let cloud = (root as NSString).appendingPathComponent("cloud")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: cloudCopy ?? stack.cloudRootDir, toPath: cloud)
        let storeURL = URL(fileURLWithPath: root + "/store.sql")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: stack.model1)
        try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: nil)
        let delegate = NameDelegate()
        let ensemble = try #require(CoreDataEnsemble(
            ensembleIdentifier: stack.ensembleIdentifier, persistentStoreURL: storeURL, persistentStoreOptions: nil,
            managedObjectModelURL: stack.testModelURL, managedObjectModel: stack.model1,
            cloudFileSystem: wrap(LocalCloudFileSystem(rootDirectory: cloud)),
            localDataRootDirectoryURL: URL(fileURLWithPath: root + "/eventData")
        ))
        defer { ensemble.dismantle() }
        ensemble.compatibilityMode = mode
        ensemble.delegate = delegate
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        let context = NSManagedObjectContext(.privateQueue)
        context.persistentStoreCoordinator = coordinator
        return stack.names(in: context)
    }
}

private extension SyncTestStack {
    func names(in context: NSManagedObjectContext) -> Set<String> {
        nonisolated(unsafe) var names = Set<String>()
        context.performAndWait {
            let parents = (try? context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Parent"))) ?? []
            names = Set(parents.compactMap { $0.value(forKey: "name") as? String })
        }
        return names
    }
}

private func names(_ range: Range<Int>) -> Set<String> { Set(range.map { "p\($0)" }) }

private let modes: [CompatibilityMode] = [.ensembles3, .ensembles2Compatible]
private let withoutUpload: [SyncOptions] = [
    [.suppressCloudFileDeposition],
    [.suppressCloudFileDeposition, .suppressRebase],
    [.suppressCloudFileDeposition, .forceRebase],
]

extension SyncTests {
@Suite("CleanUpWithoutUpload", .serialized)
@MainActor
struct CleanUpWithoutUploadTests {

    /// The error of a sync that must fail.
    private func failure(of ensemble: CoreDataEnsemble) async -> NSError? {
        do {
            try await ensemble.sync()
            Issue.record("The sync reported success")
            return nil
        } catch {
            return error as NSError
        }
    }

    /// Device 1 has published 12 parents. Device 2 has attached and not synced yet.
    private func worldWithNewDevice(_ mode: CompatibilityMode, batchSizes: [String: Int]? = nil) async throws -> World {
        let world = World(mode, batchSizes: batchSizes)
        world.addParents(0..<12, in: world.stack.context1)
        try await world.stack.ensemble1.attachPersistentStore()
        try await world.stack.ensemble1.sync()
        try #require(world.hasWholeBaseline)
        try await world.stack.ensemble2.attachPersistentStore()
        return world
    }

    // MARK: Syncs that are told not to upload

    @Test("A new device that syncs without an upload leaves the cloud as it was", arguments: modes, withoutUpload)
    func newDeviceWithoutUpload(mode: CompatibilityMode, options: SyncOptions) async throws {
        let world = try await worldWithNewDevice(mode)
        let before = world.history, old = world.baselines

        try await world.stack.ensemble2.sync(options: options)
        #expect(world.stack.names(in: world.stack.context2) == names(0..<12))
        #expect(world.history == before)
        #expect(try await world.parentsOnNewDevice() == names(0..<12))

        // The next normal sync puts its baseline in the cloud, and only then takes the old one out.
        let cloud = world.cloud2
        nonisolated(unsafe) var writes = 0, writesWithoutBaseline = 0
        cloud.afterWrite = {
            writes += 1
            if !world.hasWholeBaseline { writesWithoutBaseline += 1 }
        }
        try await world.stack.ensemble2.sync()
        #expect(writes >= 2)
        #expect(writesWithoutBaseline == 0)
        #expect(world.baselines.count == 1)
        #expect(world.baselines.isDisjoint(with: old))
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
    }

    @Test("An attached device that rebases without an upload leaves the cloud as it was", arguments: modes)
    func attachedDeviceRebasesWithoutUpload(mode: CompatibilityMode) async throws {
        let world = World(mode)
        let device = world.stack.ensemble1
        world.addParents(0..<5, in: world.stack.context1)
        try await device.attachPersistentStore()
        try await device.sync()
        for i in 5..<15 {
            world.addParents(i..<(i + 1), in: world.stack.context1)
            try await device.sync(options: .suppressRebase)
        }
        let before = world.history
        try #require(world.files("events").count == 10)
        let countBefore = try #require(try device.eventStore.fetchBaselineEvent()).globalCount

        try await device.sync(options: [.forceRebase, .suppressCloudFileDeposition])
        try #require(try #require(try device.eventStore.fetchBaselineEvent()).globalCount > countBefore, "the test needs a rebase")
        #expect(world.history == before)
        #expect(try await world.parentsOnNewDevice() == names(0..<15))

        // With the new baseline in the cloud, the old one and the events it folded go.
        try await device.sync()
        #expect(world.baselines.count == 1)
        #expect(world.baselines.isDisjoint(with: before.map { ($0 as NSString).lastPathComponent }))
        #expect(world.files("events").count < 10)
        #expect(try await world.parentsOnNewDevice() == names(0..<15))
    }

    // MARK: Upload files that cannot be prepared

    @Test("A sync that cannot write its upload files fails and leaves the cloud as it was", arguments: modes)
    func uploadFolderReadOnly(mode: CompatibilityMode) async throws {
        let world = try await worldWithNewDevice(mode)
        let before = world.history, old = world.baselines
        let folder = world.uploadFolder(world.stack.eventDataRoot2)

        world.setMode(0o500, folder)
        let error = await failure(of: world.stack.ensemble2)
        world.setMode(0o755, folder)
        #expect(error?.domain == NSCocoaErrorDomain)
        #expect(error?.code == NSFileWriteNoPermissionError)
        #expect(world.stack.ensemble2.isAttached)
        #expect(world.history == before)
        #expect(try await world.parentsOnNewDevice() == names(0..<12))

        try await world.stack.ensemble2.sync()
        #expect(world.baselines.count == 1)
        #expect(world.baselines.isDisjoint(with: old))
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
    }

    enum StopPoint: CaseIterable { case writingPart2, movingPart2 }

    @Test("A baseline of several files that stops half way is not uploaded", arguments: modes, StopPoint.allCases)
    func multipartBaselineStopsHalfWay(mode: CompatibilityMode, stop: StopPoint) async throws {
        let world = try await worldWithNewDevice(mode, batchSizes: ["Parent": 5])
        let before = world.history, old = world.baselines
        try #require(old.count == 3, "the test needs a baseline of three files: \(old)")
        let device = world.stack.ensemble2
        let upload = world.uploadFolder(world.stack.eventDataRoot2)
        let temporary = world.temporaryFolder(world.stack.eventDataRoot2)

        switch stop {
        case .writingPart2:
            // At the second batch of objects, the first file is written.
            world.log.arm(at: "Number of object changes remaining", occurrence: 2) { world.setMode(0o500, temporary) }
        case .movingPart2:
            // Something is in the way of the second file, so only the first gets into the upload folder.
            world.log.arm(at: "Migrating events out to files", occurrence: 1) {
                do {
                    let baseline = try #require(try device.eventStore.fetchBaselineEvent())
                    let store = try #require(device.eventStore.persistentStoreIdentifier)
                    let name = "\(baseline.globalCount)_\(baseline.uniqueIdentifier)_\(store.prefix(8))_2of3.cdeevent"
                    try FileManager.default.createDirectory(atPath: upload + "/" + name, withIntermediateDirectories: false)
                } catch { Issue.record(error) }
            }
        }
        let error = await failure(of: device)
        if stop == .writingPart2 { world.setMode(0o755, temporary) }
        try #require(world.log.fired)
        #expect(error?.domain == NSCocoaErrorDomain)
        #expect(world.history == before)
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
        #expect(world.stack.contentsOfDirectory(atPath: upload).isEmpty, "a full disk gets its space back")
        // (In the other case the test itself makes the folder read-only, so nothing can clear it.)
        if stop == .movingPart2 { #expect(!FileManager.default.fileExists(atPath: temporary), "the parts that did not move go too") }

        try await device.sync()
        #expect(world.baselines.count == 3)
        #expect(world.baselines.isDisjoint(with: old))
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
    }

    @Test("A disk that fills between two events fails the sync, and the next sync sends every event", arguments: modes)
    func diskFillsBetweenEvents(mode: CompatibilityMode) async throws {
        let world = try await worldWithNewDevice(mode)
        try await world.stack.ensemble2.sync()
        try await world.stack.ensemble1.sync()
        let before = world.history
        for i in 12..<15 { world.addParents(i..<(i + 1), in: world.stack.context1) }

        let upload = world.uploadFolder(world.stack.eventDataRoot1)
        world.log.arm(at: "Migrating events out to files", occurrence: 2) { world.setMode(0o500, upload) }
        let error = await failure(of: world.stack.ensemble1)
        world.setMode(0o755, upload)
        try #require(world.log.fired)
        #expect(error?.domain == NSCocoaErrorDomain)
        #expect(world.history == before)
        try await world.stack.ensemble2.sync()
        #expect(world.stack.names(in: world.stack.context2) == names(0..<12))

        try await world.stack.ensemble1.sync()
        try await world.stack.ensemble2.sync()
        #expect(world.stack.names(in: world.stack.context2) == names(0..<15))
        #expect(try await world.parentsOnNewDevice() == names(0..<15))
    }

    @Test("A disk that fills after the data files fails the sync, and the old baseline stays", arguments: modes)
    func diskFillsAfterDataFiles(mode: CompatibilityMode) async throws {
        let world = try await worldWithNewDevice(mode)
        world.addParents(20..<22, data: true, in: world.stack.context2)
        let old = world.baselines
        let upload = world.uploadFolder(world.stack.eventDataRoot2)
        world.cloud2.beforeUpload = { path in
            if path.contains("/data/") { world.setMode(0o500, upload) }
        }
        let error = await failure(of: world.stack.ensemble2)
        world.setMode(0o755, upload)
        world.cloud2.beforeUpload = nil
        #expect(error?.domain == NSCocoaErrorDomain)
        #expect(!world.files("data").isEmpty)
        #expect(world.baselines == old)
        #expect(try await world.parentsOnNewDevice() == names(0..<12))

        try await world.stack.ensemble2.sync()
        #expect(try await world.parentsOnNewDevice() == names(0..<12).union(names(20..<22)))
    }

    @Test("Data files that cannot be written or listed fail the sync before anything that names them is uploaded", arguments: modes, [true, false])
    func dataFilesCannotBePrepared(mode: CompatibilityMode, canList: Bool) async throws {
        let world = try await worldWithNewDevice(mode)
        try await world.stack.ensemble1.sync()
        let before = world.history
        world.addParents(12..<14, data: true, in: world.stack.context1)
        // 0o300: files can be opened by name, but the folder cannot be listed.
        let folder = canList ? world.uploadFolder(world.stack.eventDataRoot1) : world.dataFolder(world.stack.eventDataRoot1)
        world.setMode(canList ? 0o500 : 0o300, folder)
        let error = await failure(of: world.stack.ensemble1)
        world.setMode(0o755, folder)
        #expect(error != nil)
        if canList {
            #expect(error?.code == EnsembleError.fileAccessFailed.rawValue)
            #expect((error?.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain == NSCocoaErrorDomain)
        }
        #expect(world.history == before)

        try await world.stack.ensemble1.sync()
        #expect(world.files("data").count == 2)
        #expect(try await world.parentsOnNewDevice() == names(0..<14))
    }

    @Test("A temporary folder that cannot be made fails the sync, and the error names the cause", arguments: modes)
    func temporaryFolderCannotBeMade(mode: CompatibilityMode) async throws {
        let world = try await worldWithNewDevice(mode)
        let before = world.history
        let parent = (world.temporaryFolder(world.stack.eventDataRoot2) as NSString).deletingLastPathComponent
        world.setMode(0o500, parent)
        let error = await failure(of: world.stack.ensemble2)
        world.setMode(0o755, parent)
        #expect((error?.userInfo[NSUnderlyingErrorKey] as? NSError)?.domain == NSCocoaErrorDomain)
        #expect(world.history == before)

        try await world.stack.ensemble2.sync()
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
    }

    // MARK: Uploads that stop

    @Test("After any cloud write of a sync that replaces the baseline, a new device gets every object", arguments: modes)
    func everyCloudStateIsReadable(mode: CompatibilityMode) async throws {
        let world = try await worldWithNewDevice(mode, batchSizes: ["Parent": 5])
        world.addParents(12..<14, data: true, in: world.stack.context2)
        nonisolated(unsafe) var copies: [String] = []
        let folder = world.stack.testRootDirectory
        world.cloud2.afterWrite = {
            let copy = "\(folder)/cloudcopy\(copies.count)"
            do { try FileManager.default.copyItem(atPath: world.stack.cloudRootDir, toPath: copy) } catch { Issue.record(error) }
            copies.append(copy)
        }
        try await world.stack.ensemble2.sync()
        world.cloud2.afterWrite = nil
        #expect(copies.count >= 8, "2 data files, 3 or more baseline files up, 3 down")
        for (index, copy) in copies.enumerated() {
            let got = try await world.parentsOnNewDevice(cloudCopy: copy)
            #expect(got.isSuperset(of: names(0..<12)), "after write \(index + 1) of \(copies.count)")
        }
        #expect(try await world.parentsOnNewDevice() == names(0..<14))
    }

    enum UploadEnd: CaseIterable { case refused, cancelled }

    @Test("An upload that stops at the second file of a baseline leaves the old baseline", arguments: modes, UploadEnd.allCases)
    func uploadStopsHalfWay(mode: CompatibilityMode, end: UploadEnd) async throws {
        let world = try await worldWithNewDevice(mode, batchSizes: ["Parent": 5])
        let old = world.baselines
        let device = world.stack.ensemble2
        nonisolated(unsafe) var uploads = 0
        world.cloud2.beforeUpload = { path in
            guard path.contains("/baselines/") else { return }
            uploads += 1
            guard uploads == 2 else { return }
            if end == .cancelled { device.cancelSync() } else { throw WatchedFileSystem.Stopped() }
        }
        #expect(await failure(of: device) != nil)
        world.cloud2.beforeUpload = nil
        #expect(world.baselines.isSuperset(of: old))
        #expect(try await world.parentsOnNewDevice() == names(0..<12))

        try await device.sync()
        #expect(world.baselines.count == 3)
        #expect(world.baselines.isDisjoint(with: old))
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
    }

    // MARK: What must not change

    @Test("Syncs that only retrieve or only deposit remove nothing", arguments: modes, [SyncOptions.cloudFileRetrievalOnly, .cloudFileDepositionOnly])
    func oneWaySyncs(mode: CompatibilityMode, options: SyncOptions) async throws {
        let world = try await worldWithNewDevice(mode)
        let before = world.history
        try await world.stack.ensemble2.sync(options: options)
        #expect(world.history.isSuperset(of: before))
        #expect((world.history == before) == (options == .cloudFileRetrievalOnly))
        #expect(world.stack.names(in: world.stack.context2).isEmpty)
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
    }

    /// Device 2 owns the baseline that both devices use. (A new device writes its own form of
    /// the baseline at its first sync, and the older device takes it over unchanged.)
    private func worldWithFollower(_ mode: CompatibilityMode, batchSizes: [String: Int]? = nil, encrypted: Bool = false) async throws -> World {
        let world = World(mode, batchSizes: batchSizes, encrypted: encrypted)
        world.addParents(0..<12, in: world.stack.context1)
        try await world.stack.attachStores()
        try await world.stack.syncChangesAndSuppressRebase()
        try #require(world.wholeBaselineCount == 1)
        try requireFollower(world.stack.ensemble1, of: world.stack.ensemble2)
        return world
    }

    private func requireFollower(_ follower: CoreDataEnsemble, of owner: CoreDataEnsemble) throws {
        let baseline = try #require(try follower.eventStore.fetchBaselineEvent())
        let revision = try #require(try follower.eventStore.fetchEventRevision(eventId: baseline.id))
        try #require(revision.persistentStoreIdentifier == owner.eventStore.persistentStoreIdentifier, "the test needs a follower on the other device's baseline")
    }

    /// Device 2 rebases and uploads, and stops before it removes anything. The clean-up is left to device 1.
    private func ownerRebasesWithoutCleanUp(_ world: World) async throws {
        world.cloud2.beforeRemoval = { _ in throw WatchedFileSystem.Stopped() }
        // The encrypted file system does not pass on an error of a removal, so look at the cloud instead.
        try? await world.stack.ensemble2.sync(options: .forceRebase)
        world.cloud2.beforeRemoval = nil
        try #require(world.wholeBaselineCount == 2)
    }

    @Test("A server that does not answer the check costs the clean-up of that sync, and nothing else", arguments: modes)
    func checkDoesNotAnswer(mode: CompatibilityMode) async throws {
        let world = try await worldWithFollower(mode)
        for i in 12..<20 {
            world.addParents(i..<(i + 1), in: world.stack.context2)
            try await world.stack.ensemble2.sync(options: .suppressRebase)
        }
        try await ownerRebasesWithoutCleanUp(world)
        let before = world.history

        let media = (world.stack.testRootDirectory as NSString).appendingPathComponent("media")
        try FileManager.default.createDirectory(atPath: media, withIntermediateDirectories: true)
        try Data("image".utf8).write(to: URL(fileURLWithPath: media + "/image"))
        world.stack.ensemble1.alwaysMergeFileContent(inLocalDirectory: media, withCloudDirectory: "media")

        nonisolated(unsafe) var asked = 0
        world.cloud1.beforeConfirmation = { path in
            guard path.contains("/baselines/") else { return }
            asked += 1
            throw NSError(domain: "server", code: 7, userInfo: [NSLocalizedDescriptionKey: "secret-url"])
        }
        try await world.stack.ensemble1.sync(options: .suppressRebase)
        try requireFollower(world.stack.ensemble1, of: world.stack.ensemble2)
        #expect(asked == 1)
        #expect(world.history.isSuperset(of: before))
        #expect(world.files("files/media") == ["image"], "the file-content merge comes after the clean-up")
        #expect(world.stack.names(in: world.stack.context1) == names(0..<20))
        #expect(world.log.warnings.contains { $0.contains("server 7") })
        #expect(!world.log.warnings.contains { $0.contains("secret-url") })
        #expect(!world.log.warnings.contains { $0.contains("not known to hold the baseline") }, "one cause, one warning")

        world.cloud1.beforeConfirmation = nil
        try await world.stack.ensemble1.sync(options: .suppressRebase)
        #expect(world.baselines.count == 1)
        #expect(world.files("events").count < 8)
        #expect(try await world.parentsOnNewDevice() == names(0..<20))
    }

    @Test("A cancel during the check ends the sync and removes nothing", arguments: modes, [true, false])
    func cancelDuringCheck(mode: CompatibilityMode, checkFails: Bool) async throws {
        // A baseline of several files: a cancel after the first check must stop the second.
        let world = try await worldWithFollower(mode, batchSizes: ["Parent": 5])
        for i in 12..<20 { world.addParents(i..<(i + 1), in: world.stack.context2) }
        try await ownerRebasesWithoutCleanUp(world)
        let before = world.history
        let device = world.stack.ensemble1
        nonisolated(unsafe) var asked = 0
        world.cloud1.beforeConfirmation = { path in
            guard path.contains("/baselines/") else { return }
            asked += 1
            device.cancelSync()
            if checkFails { throw CancellationError() }
        }
        await #expect(throws: (any Error).self) { try await device.sync(options: .suppressRebase) }
        #expect(asked == 1)
        // (The sync may have uploaded an event of its own before the check.)
        #expect(world.history.isSuperset(of: before))
    }

    /// `cancelSync()` does not cancel the task, so the error of the check says nothing of it.
    @Test("A cancel during the only check ends the sync before the file contents are merged", arguments: modes, [true, false])
    func cancelDuringOnlyCheck(mode: CompatibilityMode, checkFails: Bool) async throws {
        let world = try await worldWithFollower(mode)
        for i in 12..<20 { world.addParents(i..<(i + 1), in: world.stack.context2) }
        try await ownerRebasesWithoutCleanUp(world)
        let device = world.stack.ensemble1
        let media = (world.stack.testRootDirectory as NSString).appendingPathComponent("media")
        try FileManager.default.createDirectory(atPath: media, withIntermediateDirectories: true)
        try Data("image".utf8).write(to: URL(fileURLWithPath: media + "/image"))
        device.alwaysMergeFileContent(inLocalDirectory: media, withCloudDirectory: "media")

        nonisolated(unsafe) var asked = 0
        world.cloud1.beforeConfirmation = { path in
            guard path.contains("/baselines/") else { return }
            asked += 1
            device.cancelSync()
            if checkFails { throw URLError(.timedOut) }
        }
        await #expect(throws: EnsembleError.cancelled) { try await device.sync(options: .suppressRebase) }
        #expect(asked == 1)
        #expect(world.files("files/media").isEmpty)
        #expect(!world.log.warnings.contains { $0.contains("could not be asked") }, "a cancel is not a fault of the server")

        world.cloud1.beforeConfirmation = nil
        try await device.sync(options: .suppressRebase)
        #expect(world.baselines.count == 1)
        #expect(world.files("files/media") == ["image"])
    }

    /// The rule must not keep files in a fleet that works normally: the cloud would grow for good.
    @Test("The cloud of a fleet that syncs normally does not grow", arguments: modes, [false, true])
    func cloudOfNormalFleetStaysSmall(mode: CompatibilityMode, encrypted: Bool) async throws {
        let world = try await worldWithFollower(mode, encrypted: encrypted)
        let stack = world.stack
        var next = 12
        var blob = 0

        /// Both devices save a new parent, and new data for one parent (which replaces a data file), and sync.
        func round() async throws {
            for (context, name) in [(stack.context1, "p0"), (stack.context2, "p1")] {
                world.addParents(next..<(next + 1), in: context)
                next += 1
                blob += 1
                let bytes = Data(repeating: UInt8(blob % 251), count: 12_000 + blob)
                try #require(stack.fetchParent(named: name, in: context)).setValue(bytes, forKey: "data")
                stack.save(context)
            }
            try await stack.syncChangesAndSuppressRebase()
        }
        func check(_ moment: String, eventsAtMost events: Int, dataAtMost data: Int) {
            #expect(world.baselines.count == 1 && world.hasWholeBaseline, "\(moment): \(world.baselines.count) baselines")
            #expect(world.files("events").count <= events, "\(moment)")
            #expect(world.files("data").count <= data, "\(moment)")
        }

        // Who rebases, and whether that device also cleans up.
        for (cycle, rebase) in ["owner", "follower", "owner, and the other device cleans up"].enumerated() {
            for number in 1...4 {
                try await round()
                check("cycle \(cycle), round \(number)", eventsAtMost: 6 * number + 2, dataAtMost: 2 * number + 2)
            }
            let eventsBefore = world.files("events").count, dataBefore = world.files("data").count
            switch rebase {
            case "owner": try await stack.ensemble2.sync(options: .forceRebase)
            case "follower": try await stack.ensemble1.sync(options: .forceRebase)
            default:
                try await ownerRebasesWithoutCleanUp(world)
                nonisolated(unsafe) var removedByOther = 0
                world.cloud1.beforeRemoval = { _ in removedByOther += 1 }
                try await stack.ensemble1.sync(options: .suppressRebase)
                world.cloud1.beforeRemoval = nil
                #expect(removedByOther > 0)
            }
            try await stack.syncChangesAndSuppressRebase()
            check("after the rebase by the \(rebase)", eventsAtMost: 4, dataAtMost: 4)
            #expect(world.files("events").count < eventsBefore)
            #expect(world.files("data").count < dataBefore)
        }
        #expect(stack.names(in: stack.context1) == names(0..<next))
        #expect(stack.names(in: stack.context2) == names(0..<next))
        #expect(try await world.parentsOnNewDevice() == names(0..<next))
    }

    // MARK: A known limit

    /// A device uploads only a baseline that it made. One that uses a baseline of a peer that
    /// is gone cannot put it back when the cloud loses it, until a rebase makes the baseline
    /// its own. Till then it removes nothing and logs a warning.
    @Test("Known limit: a device does not put back a peer's baseline until it rebases", arguments: modes)
    func peerBaselineComesBackOnlyAfterRebase(mode: CompatibilityMode) async throws {
        let world = try await worldWithFollower(mode)
        let device = world.stack.ensemble1
        for i in 12..<20 {
            world.addParents(i..<(i + 1), in: world.stack.context2)
            try await world.stack.ensemble2.sync(options: .suppressRebase)
        }
        try await ownerRebasesWithoutCleanUp(world)
        world.cloud1.beforeRemoval = { _ in throw WatchedFileSystem.Stopped() }
        await #expect(throws: (any Error).self) { try await device.sync(options: .suppressRebase) }
        world.cloud1.beforeRemoval = nil
        try requireFollower(device, of: world.stack.ensemble2)
        // Device 2 is gone from here on, and so is the cloud's baseline.
        for name in world.baselines { try FileManager.default.removeItem(atPath: world.stack.cloudBaselinesDir() + "/" + name) }
        let before = world.history

        for _ in 0..<3 { try await device.sync(options: .suppressRebase) }
        #expect(world.history == before)
        #expect(world.log.warnings.filter { $0.contains("not known to hold the baseline") }.count == 1, "once per launch, not at every sync")

        for i in 20..<30 { world.addParents(i..<(i + 1), in: world.stack.context1) }
        try await device.sync(options: .forceRebase)
        #expect(world.baselines.count == 1)
        #expect(try await world.parentsOnNewDevice() == names(0..<30))
    }

    // MARK: Old and new versions together

    /// An old version's sync without an upload is played by a new one plus the removal of
    /// the cloud's baseline by hand: the same cloud, and the same event store on the device.
    @Test("A device repairs a cloud from which an old version removed the baseline", arguments: modes, [true, false])
    func repairsCloudAfterOldVersion(mode: CompatibilityMode, oldDeviceSyncsFirst: Bool) async throws {
        let world = try await worldWithNewDevice(mode)
        try await world.stack.ensemble2.sync(options: .suppressCloudFileDeposition)
        for name in world.baselines { try FileManager.default.removeItem(atPath: world.stack.cloudBaselinesDir() + "/" + name) }
        #expect(try await world.parentsOnNewDevice().isEmpty)

        let first = oldDeviceSyncsFirst ? world.stack.ensemble2 : world.stack.ensemble1
        let second = oldDeviceSyncsFirst ? world.stack.ensemble1 : world.stack.ensemble2
        try await first.sync()
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
        try await second.sync()
        try await first.sync()
        #expect(world.baselines.count == 1)
        #expect(try await world.parentsOnNewDevice() == names(0..<12))
        #expect(world.stack.names(in: world.stack.context1) == names(0..<12))
        #expect(world.stack.names(in: world.stack.context2) == names(0..<12))
    }
}
}

/// The rule itself, on the cloud manager.
@Suite("CleanUpNeedsOwnBaselineInCloud", .serialized)
struct CleanUpNeedsOwnBaselineInCloudTests {
    let setup: TestEventStoreSetup
    let cloud = ExistenceSpyFileSystem()
    let manager: CloudManager
    let root: String
    /// Files that the event store does not hold: another baseline, an event and a data file.
    let outdated: [String]

    init() async throws {
        setup = try TestEventStoreSetup(loadTestModel: true)
        manager = CloudManager(eventStore: setup.eventStore, cloudFileSystem: cloud, managedObjectModel: setup.testModel!)
        root = "/\(setup.eventStore.ensembleIdentifier)"
        outdated = ["\(root)/baselines/3_other_BBBBBBBB.cdeevent", "\(root)/events/2_BBBBBBBBCC_1.cdeevent", "\(root)/data/file"]
        try await manager.createRemoteDirectoryStructure()
        for path in outdated { await cloud.inner.createFile(atPath: path, data: Data()) }
    }

    private func addBaseline(storeId: String) throws -> String {
        let baseline = try setup.addEvents(type: .baseline, storeId: storeId, globalCounts: [5], revisions: [5]).last!
        return "5_\(baseline.uniqueIdentifier)_\(storeId.prefix(8)).cdeevent"
    }

    private func outdatedLeft() async throws -> Int {
        var count = 0
        for path in outdated where try await cloud.inner.fileExists(atPath: path).exists { count += 1 }
        return count
    }

    @Test("Nothing is removed when the event store's baseline is not in the cloud")
    func baselineNotUploaded() async throws {
        _ = try addBaseline(storeId: setup.persistentStoreIdentifier)
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 3)
    }

    @Test("Nothing is removed when the event store has no baseline")
    func noBaseline() async throws {
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 3)
    }

    @Test("Nothing is removed when only the listing says that the baseline is in the cloud")
    func baselineOnlyInListing() async throws {
        let name = try addBaseline(storeId: "AAAAAAAA-1")
        cloud.phantomNamesByDirectory["\(root)/baselines"] = [name]
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 3)
    }

    @Test("Nothing is removed when only a part of the baseline is in the cloud")
    func baselineIncompleteInCloud() async throws {
        let name = try addBaseline(storeId: "AAAAAAAA-1").replacingOccurrences(of: ".cdeevent", with: "_1of2.cdeevent")
        await cloud.inner.createFile(atPath: "\(root)/baselines/\(name)", data: Data())
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 3)
    }

    @Test("A baseline that was uploaded in an earlier sync, and has gone from the cloud, does not count")
    func uploadedBaselineGone() async throws {
        let name = try addBaseline(storeId: setup.persistentStoreIdentifier)
        try await manager.snapshotRemoteFiles()
        try await manager.exportNewLocalBaseline()
        try await cloud.inner.removeItem(atPath: "\(root)/baselines/\(name)")
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 3)
    }

    @Test("Nothing is removed when the local data files cannot be listed")
    func dataFolderCannotBeListed() async throws {
        _ = try addBaseline(storeId: setup.persistentStoreIdentifier)
        try await manager.snapshotRemoteFiles()
        try await manager.exportNewLocalBaseline()
        let folder = setup.eventStore.pathToEventStoreRootDirectory + "/data"
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder)
        await #expect(throws: (any Error).self) { try await manager.removeOutdatedRemoteFiles() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        #expect(try await outdatedLeft() == 3)
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 0)
    }

    @Test("A confirmed baseline file that left the listing is confirmed again when it comes back")
    func confirmationEndsWithTheListing() async throws {
        let name = try addBaseline(storeId: "AAAAAAAA-1")
        await cloud.inner.createFile(atPath: "\(root)/baselines/\(name)", data: Data())
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        try #require(try await outdatedLeft() == 0)

        try await cloud.inner.removeItem(atPath: "\(root)/baselines/\(name)")
        try await manager.snapshotRemoteFiles()
        cloud.phantomNamesByDirectory["\(root)/baselines"] = [name]
        for path in outdated { await cloud.inner.createFile(atPath: path, data: Data()) }
        try await manager.snapshotRemoteFiles()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 3)
    }

    @Test("Outdated files go when the baseline was uploaded in this sync, or was in the cloud before", arguments: [true, false])
    func baselineInCloud(own: Bool) async throws {
        let name = try addBaseline(storeId: own ? setup.persistentStoreIdentifier : "AAAAAAAA-1")
        if !own { await cloud.inner.createFile(atPath: "\(root)/baselines/\(name)", data: Data()) }
        try await manager.snapshotRemoteFiles()
        try await manager.exportNewLocalBaseline()
        try await manager.removeOutdatedRemoteFiles()
        #expect(try await outdatedLeft() == 0)
        #expect(try await cloud.inner.fileExists(atPath: "\(root)/baselines/\(name)").exists)
    }

    @Test("The server is asked about the baseline once, and only when there is something to remove")
    func costOfTheCheck() async throws {
        let name = try addBaseline(storeId: "AAAAAAAA-1")
        await cloud.inner.createFile(atPath: "\(root)/baselines/\(name)", data: Data())
        for path in outdated { try await cloud.inner.removeItem(atPath: path) }
        for round in 0..<3 {
            if round > 0 { for path in outdated { await cloud.inner.createFile(atPath: path, data: Data()) } }
            try await manager.snapshotRemoteFiles()
            try await manager.removeOutdatedRemoteFiles()
            #expect(cloud.confirmFileExistsPaths.count == min(round, 1))
        }
        #expect(try await outdatedLeft() == 0)
    }

    @Test("Nothing is removed when the revisions of the events cannot be read")
    func revisionsCannotBeRead() async throws {
        let name = try addBaseline(storeId: setup.persistentStoreIdentifier)
        await cloud.inner.createFile(atPath: "\(root)/baselines/\(name)", data: Data())
        try await manager.snapshotRemoteFiles()
        try setup.eventStore.database?.execute("DROP TABLE revisions")
        await #expect(throws: (any Error).self) { try await manager.removeOutdatedRemoteFiles() }
        #expect(try await outdatedLeft() == 3)
        #expect(try await cloud.inner.fileExists(atPath: "\(root)/baselines/\(name)").exists)
    }

    @Test("An event store that cannot be read removes nothing and uploads nothing in silence")
    func eventStoreCannotBeRead() async throws {
        _ = try addBaseline(storeId: setup.persistentStoreIdentifier)
        try await manager.snapshotRemoteFiles()
        setup.eventStore.dismantle()
        await #expect(throws: (any Error).self) { try await manager.exportNewLocalBaseline() }
        await #expect(throws: (any Error).self) { try await manager.exportNewLocalNonBaselineEvents() }
        await #expect(throws: (any Error).self) { try await manager.removeOutdatedRemoteFiles() }
        #expect(try await outdatedLeft() == 3)
    }
}
