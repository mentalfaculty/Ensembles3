import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// What a write that the event store refuses leaves behind.
@Suite("EventStoreWriteFailure", .serialized)
@MainActor
struct EventStoreWriteFailureTests {

    /// A write that fails in the database itself, not in a test hook.
    enum Fault: Sendable {
        case identifiers, changes, changesAfterFirstBatch, finalizing, full
        /// These two can only fail before the first object is imported
        case timestamp, revision

        static let duringImport: [Fault] = [.identifiers, .changes, .changesAfterFirstBatch, .finalizing, .full]

        func start(_ store: EventStore) throws {
            let db = try #require(store.database)
            let refuse = "BEGIN SELECT RAISE(ABORT, 'test fault'); END"
            let insert = "NEW.type = \(ObjectChangeType.insert.rawValue)"
            switch self {
            case .identifiers: try db.execute("CREATE TRIGGER fault BEFORE INSERT ON global_identifiers \(refuse)")
            case .changes: try db.execute("CREATE TRIGGER fault BEFORE INSERT ON object_changes WHEN \(insert) \(refuse)")
            case .changesAfterFirstBatch: try db.execute("CREATE TRIGGER fault BEFORE INSERT ON object_changes WHEN \(insert) AND (SELECT count(*) FROM object_changes) >= 500 \(refuse)")
            case .finalizing: try db.execute("CREATE TRIGGER fault BEFORE UPDATE OF type ON events \(refuse)")
            case .timestamp: try db.execute("CREATE TRIGGER fault BEFORE UPDATE OF timestamp ON events \(refuse)")
            case .revision: try db.execute("CREATE TRIGGER fault BEFORE INSERT ON revisions \(refuse)")
            case .full:
                guard case .integer(let pages)? = try db.query("PRAGMA page_count").first?.first else { return }
                _ = try db.query("PRAGMA max_page_count = \(pages)")
            }
        }

        func stop(_ store: EventStore) throws {
            guard let db = store.database else { return }
            try db.execute("DROP TRIGGER IF EXISTS fault")
            _ = try db.query("PRAGMA max_page_count = 1073741823")
        }
    }

    final class FaultAtImport: @unchecked Sendable {
        var result: Result<Void, Error>?
    }

    func names(_ context: NSManagedObjectContext, _ stack: SyncTestStack) -> Set<String> {
        context.reset()
        return Set(stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String })
    }

    @Test("An attach fails when the import cannot store everything, and a later attach is complete", arguments: Fault.duringImport)
    func refusedImport(fault: Fault) async throws {
        let stack = SyncTestStack()
        for i in 0..<600 { stack.insertParent(name: "p\(i)", in: stack.context1) }
        stack.save(stack.context1)
        try await stack.ensemble2.attachPersistentStore()
        try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2)
        let cloudFiles = try FileManager.default.subpathsOfDirectory(atPath: stack.cloudRootDir).sorted()

        // The attach makes the event store, so the fault starts when the import asks for identifiers
        let started = FaultAtImport(), store = stack.ensemble1.eventStore
        stack.globalIdentifiersBlock = { @Sendable objects in
            if started.result == nil { started.result = Result { try fault.start(store) } }
            return objects.map { $0.value(forKey: "name") as! String }
        }
        await #expect(throws: SQLiteError.self) { try await stack.ensemble1.attachPersistentStore() }
        try #require(started.result).get()
        #expect(!stack.ensemble1.isAttached)
        #expect(!stack.ensemble1.eventStore.containsEventData)
        #expect(names(stack.context1, stack).count == 600, "the app's own data is untouched")
        #expect(try FileManager.default.subpathsOfDirectory(atPath: stack.cloudRootDir).sorted() == cloudFiles, "nothing is in the cloud")

        try fault.stop(stack.ensemble1.eventStore)
        try await stack.ensemble1.attachPersistentStore()
        try await stack.syncChangesAndSuppressRebase()
        stack.ensemble1.eventStore.needsFullIntegration = true
        try await stack.syncChangesAndSuppressRebase()
        #expect(names(stack.context1, stack).count == 600)
        #expect(names(stack.context2, stack).count == 600)
    }

    @Test("An attach that leaves out the local data fails too when it cannot store its baseline", arguments: [Fault.finalizing, .timestamp, .revision])
    func refusedEmptyBaseline(fault: Fault) async throws {
        let stack = SyncTestStack()
        let store = stack.ensemble1.eventStore
        let delegate = FaultBeforeImport { try fault.start(store) }
        stack.ensemble1.delegate = delegate
        await #expect(throws: SQLiteError.self) { try await stack.ensemble1.attachPersistentStore(seedPolicy: .excludeLocalData) }
        try #require(delegate.result).get()
        #expect(!stack.ensemble1.isAttached)
        #expect(!stack.ensemble1.eventStore.containsEventData)
    }

    /// The attach removes the event store after a failure, so only a direct import shows this.
    /// A baseline with its real type and no revision would stay there if the process died first.
    @Test("An import that cannot start its baseline does not give it its real type")
    func refusedBaselineStaysIncomplete() async throws {
        let stack = SyncTestStack()
        let store = stack.ensemble1.eventStore
        try store.prepareNewEventStore()
        try Fault.revision.start(store)
        let importer = PersistentStoreImporter(persistentStoreAtPath: stack.testStoreURL1.path, managedObjectModel: stack.model1, eventStore: store)
        importer.importPersistentStoreData = false
        await #expect(throws: SQLiteError.self) { try await importer.performImport() }
        #expect(try store.fetchBaselineEvents().isEmpty)
        try store.removeEventStore()
    }

    /// No identifier is not a failed write. An error here would stop these apps from attaching at all.
    @Test("An attach works when an entity has no global identifiers")
    func objectsWithoutIdentifiers() async throws {
        let stack = SyncTestStack()
        stack.insertParent(name: "p", in: stack.context1)
        stack.insertChild(name: "c", in: stack.context1)
        stack.save(stack.context1)
        stack.globalIdentifiersBlock = { @Sendable objects in
            objects.first?.entity.name == "Child" ? [] : objects.map { $0.value(forKey: "name") as! String }
        }
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        #expect(names(stack.context2, stack) == ["p"])
        #expect(stack.fetchChildren(in: stack.context2).isEmpty)
    }

    /// The other changes of the save go out, as before. The insert is lost: see the open
    /// question of the save token in the task list.
    @Test("A save whose inserts are refused still records its other changes")
    func refusedSave() async throws {
        let stack = SyncTestStack()
        for name in ["kept", "old"] { stack.insertParent(name: name, in: stack.context1) }
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        try Fault.changes.start(stack.ensemble1.eventStore)
        let parents = stack.fetchParents(in: stack.context1)
        stack.insertParent(name: "new", in: stack.context1)
        parents.first { $0.value(forKey: "name") as? String == "kept" }?.setValue(5.0, forKey: "doubleProperty")
        parents.first { $0.value(forKey: "name") as? String == "old" }.map(stack.context1.delete)
        stack.save(stack.context1)
        try await stack.syncChangesAndSuppressRebase()
        #expect(names(stack.context2, stack) == ["kept"])
        #expect(stack.fetchParents(in: stack.context2).first?.value(forKey: "doubleProperty") as? Double == 5)
    }
}

private final class FaultBeforeImport: NSObject, CoreDataEnsembleDelegate, @unchecked Sendable {
    let start: () throws -> Void
    var result: Result<Void, Error>?
    init(_ start: @escaping () throws -> Void) { self.start = start }
    func coreDataEnsembleWillImportStore(_ ensemble: CoreDataEnsemble) { result = Result { try start() } }
    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, globalIdentifiersForManagedObjects objects: [NSManagedObject]) -> [String] {
        objects.map { $0.value(forKey: "name") as? String ?? "" }
    }
}
}
