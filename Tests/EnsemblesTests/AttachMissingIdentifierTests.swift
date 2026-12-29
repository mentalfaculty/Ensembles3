import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory

extension SyncTests {
/// An attach to a store in which an object has no global identifier. Up to 3.2.4 the whole import
/// batch stayed out of the baseline, and a full integration deleted those objects on this device.
@Suite("AttachMissingIdentifier", .serialized)
@MainActor
struct AttachMissingIdentifierTests {

    /// How an app answers for a batch in which one object has no identifier.
    enum Answer: CaseIterable { case nothingForTheBatch, emptyString, tooFew }

    /// Gives the name of an object as its identifier.
    func giveNames(_ stack: SyncTestStack, _ answer: Answer) {
        stack.globalIdentifiersBlock = Self.names(answer)
    }

    nonisolated static func names(_ answer: Answer) -> @Sendable ([NSManagedObject]) -> [String] {
        { objects in
            let names = objects.map { $0.value(forKey: "name") as? String ?? "" }
            switch answer {
            case .nothingForTheBatch: return names.contains("") ? [] : names
            case .emptyString: return names
            case .tooFew: return names.filter { !$0.isEmpty } // as an app that uses `compactMap`
            }
        }
    }

    /// `good` Parents with a name. The one at `badIndex` has none.
    func fill(_ stack: SyncTestStack, good: Int, badIndex: Int) {
        for i in 0...good {
            stack.insertParent(name: i == badIndex ? nil : "p\(i)", in: stack.context1)
            stack.save(stack.context1) // One save each, so that the rows have this order
        }
    }

    func expectFailedAttach(_ stack: SyncTestStack, _ ensemble: CoreDataEnsemble, sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(throws: EnsembleError.invalidGlobalIdentifier, sourceLocation: sourceLocation) {
            try await ensemble.attachPersistentStore()
        }
        #expect(!ensemble.isAttached, sourceLocation: sourceLocation)
        #expect(!ensemble.eventStore.containsEventData, sourceLocation: sourceLocation)
    }

    /// Batch size 0 is the default of 500. With 5, the object is in the first, a middle or the last batch.
    @Test("The attach fails, changes nothing, and works after the repair",
          arguments: Answer.allCases, [(0, 7), (5, 0), (5, 12), (5, 20)])
    func attachFailsAndRepairs(answer: Answer, sizeAndIndex: (Int, Int)) async throws {
        let (batchSize, badIndex) = sizeAndIndex
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSize == 0 ? nil : ["Parent": batchSize])
        giveNames(stack, answer)
        fill(stack, good: 20, badIndex: badIndex)

        await expectFailedAttach(stack, stack.ensemble1)
        #expect(stack.contentsOfDirectory(atPath: stack.cloudBaselinesDir()).isEmpty)
        #expect(stack.contentsOfDirectory(atPath: stack.cloudEventsDir()).isEmpty)
        stack.context1.reset()
        #expect(stack.fetchParents(in: stack.context1).count == 21)

        for parent in stack.fetchParents(in: stack.context1) where parent.value(forKey: "name") == nil {
            parent.setValue("repaired", forKey: "name")
        }
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            #expect(stack.fetchParents(in: context).count == 21)
            #expect(stack.fetchParent(named: "repaired", in: context) != nil)
        }
    }

    @Test("The first of two devices keeps all its objects when the second cannot attach", arguments: Answer.allCases)
    func otherDeviceIsUntouched(answer: Answer) async throws {
        let stack = SyncTestStack()
        giveNames(stack, answer)
        stack.insertParent(name: "first", in: stack.context1)
        stack.save(stack.context1)
        try await stack.ensemble1.attachPersistentStore()
        try await stack.syncEnsemble(stack.ensemble1)
        stack.insertParent(name: "second", in: stack.context2)
        stack.insertParent(in: stack.context2)
        stack.save(stack.context2)

        await expectFailedAttach(stack, stack.ensemble2)
        stack.ensemble1.eventStore.needsFullIntegration = true
        try await stack.syncEnsemble(stack.ensemble1)
        stack.context1.reset()
        #expect(stack.fetchParents(in: stack.context1).compactMap { $0.value(forKey: "name") as? String } == ["first"])
    }

    /// An app that does this must not stop syncing after an update. (A full integration on device 1
    /// would delete its children, as before: the Manual says to use `CDEIgnoredKey`.)
    @Test("An entity that never gets identifiers is left out, as before", arguments: [0, 2])
    func entityWithoutIdentifiers(batchSize: Int) async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSize == 0 ? nil : ["Parent": batchSize, "Child": batchSize])
        stack.globalIdentifiersBlock = { @Sendable objects in
            objects.contains { $0.entity.name == "Child" } ? [] : objects.map { $0.value(forKey: "name") as! String }
        }
        for i in 0..<5 {
            stack.insertParent(name: "p\(i)", in: stack.context1)
            stack.insertChild(name: "c\(i)", in: stack.context1)
        }
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        #expect(stack.fetchParents(in: stack.context2).count == 5)
        #expect(stack.fetchChildren(in: stack.context2).isEmpty)
        stack.context1.reset()
        #expect(stack.fetchChildren(in: stack.context1).count == 5)
    }

    /// The first batches look like an entity without identifiers. A later one shows that it has them.
    @Test("Whole batches without identifiers fail the attach when a later batch has them")
    func laterBatchHasIdentifiers() async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: ["Parent": 2])
        giveNames(stack, .nothingForTheBatch)
        for i in 0..<6 {
            stack.insertParent(name: i < 4 ? nil : "p\(i)", in: stack.context1)
            stack.save(stack.context1)
        }
        await expectFailedAttach(stack, stack.ensemble1)
    }

    @Test("A container reports the error, and syncs after the repair", arguments: Answer.allCases)
    func container(answer: Answer) async throws {
        let fixture = EnsembleContainerTests.TestFixture()
        defer { fixture.cleanup() }
        let container = try #require(CoreDataEnsembleContainer(name: "test", storeURL: fixture.storeURL, managedObjectModel: fixture.model, managedObjectModels: [fixture.model], cloudFileSystem: fixture.cloudFS,
                                                               configuration: EnsembleContainerConfiguration(autoSyncPolicy: .manual, localDataRootDirectoryURL: fixture.rootDir)))
        container.globalIdentifiers = Self.names(answer)
        let errors = ErrorList()
        container.didEncounterError = { @Sendable error in errors.add(error) }
        NSEntityDescription.insertNewObject(forEntityName: "Parent", into: container.viewContext).setValue("good", forKey: "name")
        let bad = NSEntityDescription.insertNewObject(forEntityName: "Parent", into: container.viewContext)
        try container.viewContext.save()

        #expect(await container.sync() == false)
        #expect(errors.all == [.invalidGlobalIdentifier])
        bad.setValue("repaired", forKey: "name")
        try container.viewContext.save()
        #expect(await container.sync())
        #expect(errors.all.count == 1)
        let store = container.ensemble.eventStore
        let baseline = try #require(try store.fetchBaselineEvents().first)
        #expect(try store.fetchObjectChanges(eventId: baseline.id, nameOfEntity: "Parent").count == 2)
    }

    /// The only object of its entity has none, so no other object tells that the entity syncs. `Syncable` does.
    /// In a debug build an attach does not stop the app on this.
    @Test("A Syncable object without an identifier fails the attach", arguments: [0, 3])
    func syncable(others: Int) async throws {
        let model = SyncableHelperTests.makeModel()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AttachMissingIdentifier_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.sqlite")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL)
        let context = NSManagedObjectContext(.mainQueue)
        context.persistentStoreCoordinator = coordinator
        let bad = NSEntityDescription.insertNewObject(forEntityName: "Item", into: context)
        for i in 0..<others {
            NSEntityDescription.insertNewObject(forEntityName: "Item", into: context).setValue("id\(i)", forKey: "uniqueID")
        }
        try context.save()

        let ensemble = try #require(CoreDataEnsemble(ensembleIdentifier: "test", persistentStoreURL: storeURL, managedObjectModel: model, managedObjectModels: [model],
                                                     cloudFileSystem: MemoryCloudFileSystem(), localDataRootDirectoryURL: root.appendingPathComponent("events")))
        defer { ensemble.dismantle() }
        let delegate = SyncableDelegate()
        ensemble.delegate = delegate
        await #expect(throws: EnsembleError.invalidGlobalIdentifier) { try await ensemble.attachPersistentStore() }
        #expect(!ensemble.isAttached)

        bad.setValue("repaired", forKey: "uniqueID")
        try context.save()
        try await ensemble.attachPersistentStore()
        #expect(ensemble.isAttached)
        let baseline = try #require(try ensemble.eventStore.fetchBaselineEvents().first)
        #expect(try ensemble.eventStore.fetchObjectChanges(eventId: baseline.id, nameOfEntity: "Item").count == others + 1)
        withExtendedLifetime(delegate) {}
    }
}
}

private final class SyncableDelegate: CoreDataEnsembleDelegate, @unchecked Sendable {
    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, globalIdentifiersForManagedObjects objects: [NSManagedObject]) -> [String] {
        ensemble.syncableGlobalIdentifiers(forManagedObjects: objects)
    }
}

private final class ErrorList: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [EnsembleError?] = []
    var all: [EnsembleError?] { lock.withLock { errors } }
    func add(_ error: Error) { lock.withLock { errors.append(error as? EnsembleError) } }
}
