import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesLocalFile

/// Two-peer sync test harness with two `CoreDataEnsemble` instances
/// sharing a single `LocalCloudFileSystem`. Mirrors the ObjC `CDESyncTest` base class.
final class SyncTestStack: NSObject, CoreDataEnsembleDelegate, @unchecked Sendable {

    let context1: NSManagedObjectContext
    let context2: NSManagedObjectContext
    let model1: NSManagedObjectModel
    let model2: NSManagedObjectModel
    /// A var only so `reopenEnsemble1()` can stand in for an app relaunch; it is replaced
    /// only after the old ensemble is dismantled, when no delegate callback can read it.
    private(set) var ensemble1: CoreDataEnsemble
    let ensemble2: CoreDataEnsemble

    let testRootDirectory: String
    let cloudRootDir: String
    let eventDataRoot1: String
    let eventDataRoot2: String
    let testStoreURL1: URL
    let testStoreURL2: URL

    let testModelURL: URL
    let ensembleIdentifier: String

    // Delegate customization hooks
    var globalIdentifiersBlock: (([NSManagedObject]) -> [String])?
    var shouldSaveBlock: ((CoreDataEnsemble, NSManagedObjectContext, NSManagedObjectContext) -> Void)?
    var shouldFailMerge = false
    /// Called after a merge save was merged into the device's context, still inside the merge.
    var didMergeBlock: ((CoreDataEnsemble) -> Void)?
    /// The errors of forced detaches, in the order the delegate got them.
    var detachErrors: [Error] = []

    override convenience init() {
        self.init(rootDirectory: nil)
    }

    /// `rootDirectory`: where the stores, the cloud folder and the event data go (a fresh
    /// folder in the temporary directory when nil), e.g. a small disk image a test fills.
    /// `batchSizes`: a merge batch size per entity name, set on this stack's own copy of the
    /// model. It replaces the sizes the test model has.
    /// `modifyModel`: any other change to this stack's own copy of the model.
    /// `cloudFileSystems`: the file systems of device 1 and device 2 (by default two
    /// `LocalCloudFileSystem`s on one folder). `ensembleIdentifier`: the ensemble's
    /// name in the cloud.
    init(rootDirectory: String?, batchSizes: [String: Int]? = nil, modifyModel: ((NSManagedObjectModel) -> Void)? = nil,
         ensembleIdentifier: String = "com.ensembles.synctest",
         cloudFileSystems: (any CloudFileSystem, any CloudFileSystem)? = nil) {
        self.ensembleIdentifier = ensembleIdentifier
        let rootDir = rootDirectory ?? (NSTemporaryDirectory() as NSString).appendingPathComponent("CDESyncTest_\(ProcessInfo.processInfo.globallyUniqueString)")
        try! FileManager.default.createDirectory(atPath: rootDir, withIntermediateDirectories: true)
        self.testRootDirectory = rootDir

        // Test model
        let modelURL = Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd")!
        self.testModelURL = modelURL

        // First store
        let storeFile1 = (rootDir as NSString).appendingPathComponent("store1.sql")
        let storeURL1 = URL(fileURLWithPath: storeFile1)
        self.testStoreURL1 = storeURL1

        var m1 = TestModelCache.model(for: modelURL)!
        if batchSizes != nil || modifyModel != nil {
            m1 = m1.copy() as! NSManagedObjectModel
            if let batchSizes {
                for entity in m1.entities {
                    var info = entity.userInfo ?? [:]
                    info["CDEMigrationBatchSizeKey"] = batchSizes[entity.name!]
                    entity.userInfo = info
                }
            }
            modifyModel?(m1)
        }
        self.model1 = m1
        let psc1 = NSPersistentStoreCoordinator(managedObjectModel: m1)
        try! psc1.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL1, options: nil)

        let ctx1 = NSManagedObjectContext(.mainQueue)
        ctx1.persistentStoreCoordinator = psc1
        ctx1.stalenessInterval = 0.0
        ctx1.mergePolicy = NSMergePolicy.mergeByPropertyStoreTrump
        self.context1 = ctx1

        // Cloud
        let cloudDir = (rootDir as NSString).appendingPathComponent("cloudfiles")
        try! FileManager.default.createDirectory(atPath: cloudDir, withIntermediateDirectories: true)
        self.cloudRootDir = cloudDir

        let cloudFS1: any CloudFileSystem = cloudFileSystems?.0 ?? LocalCloudFileSystem(rootDirectory: cloudDir)
        let edRoot1 = (rootDir as NSString).appendingPathComponent("eventData1")
        self.eventDataRoot1 = edRoot1

        let ens1 = CoreDataEnsemble(
            ensembleIdentifier: ensembleIdentifier,
            persistentStoreURL: storeURL1,
            persistentStoreOptions: nil,
            managedObjectModelURL: modelURL,
            managedObjectModel: m1,
            cloudFileSystem: cloudFS1,
            localDataRootDirectoryURL: URL(fileURLWithPath: edRoot1)
        )!
        self.ensemble1 = ens1

        // Second store
        let storeFile2 = (rootDir as NSString).appendingPathComponent("store2.sql")
        let storeURL2 = URL(fileURLWithPath: storeFile2)
        self.testStoreURL2 = storeURL2

        let m2 = m1  // Use same model instance for both ensembles
        self.model2 = m2
        let psc2 = NSPersistentStoreCoordinator(managedObjectModel: m2)
        try! psc2.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL2, options: nil)

        let ctx2 = NSManagedObjectContext(.mainQueue)
        ctx2.persistentStoreCoordinator = psc2
        ctx2.stalenessInterval = 0.0
        ctx2.mergePolicy = NSMergePolicy.mergeByPropertyStoreTrump
        self.context2 = ctx2

        let cloudFS2: any CloudFileSystem = cloudFileSystems?.1 ?? LocalCloudFileSystem(rootDirectory: cloudDir)
        let edRoot2 = (rootDir as NSString).appendingPathComponent("eventData2")
        self.eventDataRoot2 = edRoot2

        let ens2 = CoreDataEnsemble(
            ensembleIdentifier: ensembleIdentifier,
            persistentStoreURL: storeURL2,
            persistentStoreOptions: nil,
            managedObjectModelURL: modelURL,
            managedObjectModel: m2,
            cloudFileSystem: cloudFS2,
            localDataRootDirectoryURL: URL(fileURLWithPath: edRoot2)
        )!
        self.ensemble2 = ens2

        super.init()

        ens1.delegate = self
        ens2.delegate = self
    }

    deinit {
        ensemble1.dismantle()
        ensemble2.dismantle()
        context1.performAndWait {
            context1.reset()
            if let store = context1.persistentStoreCoordinator?.persistentStores.first {
                try? context1.persistentStoreCoordinator?.remove(store)
            }
        }
        context2.performAndWait {
            context2.reset()
            if let store = context2.persistentStoreCoordinator?.persistentStores.first {
                try? context2.persistentStoreCoordinator?.remove(store)
            }
        }
        try? FileManager.default.removeItem(atPath: testRootDirectory)
    }

    // MARK: - Delegate

    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, didSaveMergeChangesWith notification: Notification) {
        nonisolated(unsafe) let notif = notification
        if ensemble === ensemble1 {
            context1.performAndWait {
                context1.mergeChanges(fromContextDidSave: notif)
            }
        } else if ensemble === ensemble2 {
            context2.performAndWait {
                context2.mergeChanges(fromContextDidSave: notif)
            }
        }
        didMergeBlock?(ensemble)
    }

    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, didDetachWithError error: Error) {
        detachErrors.append(error)
    }

    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, globalIdentifiersForManagedObjects objects: [NSManagedObject]) -> [String] {
        if let block = globalIdentifiersBlock {
            return block(objects)
        }
        // Default for tests: derive a non-empty identifier from `name` (when the entity
        // has that attribute) or fall back to storeURI so attach passes the
        // missingGlobalIdentifierSource check.
        return objects.map { obj in
            if obj.entity.attributesByName["name"] != nil,
               let name = obj.value(forKey: "name") as? String, !name.isEmpty {
                return name
            }
            // Test-only identifier: object URIs never match across devices and are not valid production global identifiers. See "Global Identifiers" in the Manual.
            return obj.objectID.uriRepresentation().absoluteString
        }
    }

    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, shouldSaveMergedChangesIn savingContext: NSManagedObjectContext, reparationContext: NSManagedObjectContext) -> Bool {
        shouldSaveBlock?(ensemble, savingContext, reparationContext)
        return !shouldFailMerge
    }

    /// Dismantles ensemble 1 and makes a new one for the same store, cloud and event data,
    /// as an app launch does. Returns the new ensemble, or nil when the initializer gave
    /// none (ensemble 1 then stays the dismantled one). `cloudFileSystem`: the new
    /// launch's file system (by default a `LocalCloudFileSystem` on the stack's folder).
    @discardableResult
    func reopenEnsemble1(cloudFileSystem: (any CloudFileSystem)? = nil) -> CoreDataEnsemble? {
        ensemble1.dismantle()
        guard let ens = CoreDataEnsemble(
            ensembleIdentifier: ensembleIdentifier,
            persistentStoreURL: testStoreURL1,
            persistentStoreOptions: nil,
            managedObjectModelURL: testModelURL,
            managedObjectModel: model1,
            cloudFileSystem: cloudFileSystem ?? LocalCloudFileSystem(rootDirectory: cloudRootDir),
            localDataRootDirectoryURL: URL(fileURLWithPath: eventDataRoot1)
        ) else { return nil }
        ens.delegate = self
        ensemble1 = ens
        return ens
    }

    // MARK: - Attach / Merge / Sync

    func attachStores() async throws {
        try await ensemble1.attachPersistentStore()
        try await ensemble2.attachPersistentStore()
    }

    func syncEnsemble(_ ensemble: CoreDataEnsemble) async throws {
        try await ensemble.sync()
    }

    func rebaseEnsemble(_ ensemble: CoreDataEnsemble) async throws {
        try await ensemble.sync(options: .forceRebase)
    }

    func syncEnsembleAndSuppressRebase(_ ensemble: CoreDataEnsemble) async throws {
        try await ensemble.sync(options: .suppressRebase)
    }

    func syncChanges() async throws {
        try await syncEnsemble(ensemble1)
        try await syncEnsemble(ensemble2)
        try await syncEnsemble(ensemble1)
        try await syncEnsemble(ensemble2)
    }

    func syncChangesAndSuppressRebase() async throws {
        try await syncEnsembleAndSuppressRebase(ensemble1)
        try await syncEnsembleAndSuppressRebase(ensemble2)
        try await syncEnsembleAndSuppressRebase(ensemble1)
        try await syncEnsembleAndSuppressRebase(ensemble2)
    }

    func attachEnsemble(_ ensemble: CoreDataEnsemble) async throws {
        try await ensemble.attachPersistentStore()
    }

    func detachEnsemble(_ ensemble: CoreDataEnsemble) async throws {
        try await ensemble.detachPersistentStore()
    }

    // MARK: - Fetch Helpers

    func fetchObjects(entity: String, in context: NSManagedObjectContext) -> [NSManagedObject] {
        nonisolated(unsafe) var result: [NSManagedObject] = []
        context.performAndWait {
            let fetch = NSFetchRequest<NSManagedObject>(entityName: entity)
            result = (try? context.fetch(fetch)) ?? []
        }
        return result
    }

    func fetchParents(in context: NSManagedObjectContext) -> [NSManagedObject] {
        fetchObjects(entity: "Parent", in: context)
    }

    func fetchChildren(in context: NSManagedObjectContext) -> [NSManagedObject] {
        fetchObjects(entity: "Child", in: context)
    }

    func save(_ context: NSManagedObjectContext) {
        context.performAndWait {
            try! context.save()
        }
    }

    // MARK: - Insert Helpers

    @discardableResult
    func insertParent(name: String? = nil, in context: NSManagedObjectContext) -> NSManagedObject {
        insertObject(entity: "Parent", name: name, in: context)
    }

    @discardableResult
    func insertChild(name: String? = nil, in context: NSManagedObjectContext) -> NSManagedObject {
        insertObject(entity: "Child", name: name, in: context)
    }

    @discardableResult
    func insertObject(entity: String, name: String? = nil, in context: NSManagedObjectContext) -> NSManagedObject {
        let obj = NSEntityDescription.insertNewObject(forEntityName: entity, into: context)
        if let name { obj.setValue(name, forKey: "name") }
        return obj
    }

    // MARK: - Fetch-by-Name Helpers

    func fetchParent(named name: String, in context: NSManagedObjectContext) -> NSManagedObject? {
        fetchParents(in: context).first { ($0.value(forKey: "name") as? String) == name }
    }

    func fetchChild(named name: String, in context: NSManagedObjectContext) -> NSManagedObject? {
        fetchChildren(in: context).first { ($0.value(forKey: "name") as? String) == name }
    }

    // MARK: - File System Helpers

    func cloudBaselinesDir() -> String {
        (cloudRootDir as NSString).appendingPathComponent(ensembleIdentifier + "/baselines")
    }

    func cloudEventsDir() -> String {
        (cloudRootDir as NSString).appendingPathComponent(ensembleIdentifier + "/events")
    }

    func contentsOfDirectory(atPath path: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }
}
