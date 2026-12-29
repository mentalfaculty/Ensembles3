import Testing
import Foundation
import CoreData
import SQLite3
@_spi(Testing) import Ensembles

/// The app's save went well, and Ensembles could not record it, or not all of it. The store then
/// holds more than any position names, and the next sync succeeds. A position from then on would
/// let another store without the object pass, so none is given.
extension SyncTests {
@Suite("UnrecordedSave", .serialized) @MainActor struct UnrecordedSaveTests {
    let stack = SyncTestStack()
    var a: CoreDataEnsemble { stack.ensemble1 }
    var b: CoreDataEnsemble { stack.ensemble2 }

    /// Why the save has no complete record.
    enum Fault: CaseIterable, Sendable {
        /// The transaction of the capture throws at its commit, and everything in it is undone.
        case commit
        /// The event is not made.
        case event
        /// The event is complete by its type, and lacks the new object.
        case insert
        /// The event is complete by its type, and lacks the change of an object.
        case update
        /// As `insert`, for a deletion.
        case delete
        /// The app gives no identifiers for the new objects.
        case identifiers
    }

    static let flagKey = "hasUnrecordedSave"
    private var metadataFile: String { stack.eventDataRoot1 + "/" + stack.ensembleIdentifier + "/store-metadata.plist" }

    private func metadata() throws -> [String: Any] {
        try #require(NSDictionary(contentsOfFile: metadataFile) as? [String: Any])
    }

    private func marks() throws -> [String] {
        try #require(try metadata()["incompleteMandatoryEventIdentifiers"] as? [String])
    }

    private func names(_ context: NSManagedObjectContext) -> Set<String> {
        context.performAndWait { context.refreshAllObjects() }
        return Set(stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String })
    }

    private func add(_ name: String, to context: NSManagedObjectContext) {
        stack.insertParent(name: name, in: context)
        stack.save(context)
    }

    /// Both devices hold "a" and "b" and are in step.
    private func start() async throws {
        add("a", to: stack.context1)
        add("b", to: stack.context2)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        try await stack.syncChangesAndSuppressRebase()
        #expect(names(stack.context1) == ["a", "b"] && names(stack.context2) == ["a", "b"])
    }

    /// A save by the app on device 1 that the event store refuses. Returns the number of save
    /// events that it added.
    @discardableResult
    private func saveRefused(by fault: Fault) throws -> Int {
        let database = try #require(a.eventStore.database)
        let refuse = "BEGIN SELECT RAISE(ABORT, 'test fault'); END"
        func onChange(_ type: ObjectChangeType) -> String {
            "CREATE TRIGGER fault BEFORE INSERT ON object_changes WHEN NEW.type = \(type.rawValue) \(refuse)"
        }
        switch fault {
        case .commit:
            // A foreign key that is checked at the commit, and broken by the last step of a capture.
            try database.execute("CREATE TABLE fault_rows (event INTEGER REFERENCES events(id) DEFERRABLE INITIALLY DEFERRED)")
            try database.execute("CREATE TRIGGER fault AFTER UPDATE OF type ON events BEGIN INSERT INTO fault_rows VALUES (-1); END")
        case .event: try database.execute("CREATE TRIGGER fault BEFORE INSERT ON events \(refuse)")
        case .insert: try database.execute(onChange(.insert))
        case .update: try database.execute(onChange(.update))
        case .delete: try database.execute(onChange(.delete))
        case .identifiers: stack.globalIdentifiersBlock = { _ in [] }
        }
        defer { stack.globalIdentifiersBlock = nil }

        func saves() throws -> Int { try a.eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: nil).count }
        let before = try saves()
        switch fault {
        case .update: try #require(stack.fetchParent(named: "a", in: stack.context1)).setValue(5.0, forKey: "doubleProperty")
        case .delete: stack.context1.delete(try #require(stack.fetchParent(named: "a", in: stack.context1)))
        default: stack.insertParent(name: "lost", in: stack.context1)
        }
        stack.save(stack.context1)

        try database.execute("DROP TRIGGER IF EXISTS fault")
        try database.execute("DROP TABLE IF EXISTS fault_rows")
        return try saves() - before
    }

    private func expectRefused(_ ensemble: CoreDataEnsemble, _ line: SourceLocation = #_sourceLocation) async {
        #expect(ensemble.isAttached, sourceLocation: line)
        for includingOwnSaves in [true, false] {
            await #expect(throws: EnsembleError.disallowedStateChange, sourceLocation: line) {
                _ = try await ensemble.syncPosition(includingOwnSaves: includingOwnSaves)
            }
        }
    }

    /// While `block` runs, the metadata file cannot be written. The database can: its files are open.
    private func withUnwritableMetadata(_ block: () async throws -> Void) async throws {
        let folder = (metadataFile as NSString).deletingLastPathComponent
        let before = try Data(contentsOf: URL(fileURLWithPath: metadataFile))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        try await block()
        #expect(try Data(contentsOf: URL(fileURLWithPath: metadataFile)) == before, "the metadata file was written")
    }

    // MARK: The refusal

    @Test("A save that is not recorded, or not all of it: the sync succeeds, and the position is refused", arguments: Fault.allCases)
    func refused(fault: Fault) async throws {
        try await start()
        let older = try await a.syncPosition()
        // The last event of A changes no objects. B counts it at its next merge.
        add("c", to: stack.context2)
        try await stack.syncChangesAndSuppressRebase()
        #expect(try await b.hasMerged(older))

        let added = try saveRefused(by: fault)
        #expect(added == (fault == .commit || fault == .event ? 0 : 1))
        #expect(a.eventStore.incompleteMandatoryEventIdentifiers.isEmpty)
        await expectRefused(a)
        try await stack.syncChangesAndSuppressRebase()
        await expectRefused(a)
        #expect(stack.detachErrors.isEmpty)
        if fault != .update && fault != .delete {
            #expect(names(stack.context1) == ["a", "b", "c", "lost"])
            #expect(names(stack.context2) == ["a", "b", "c"])
        }

        #expect(try await a.hasMerged(older))
        #expect(try await b.hasMerged(older))
        _ = try await b.syncPosition()
    }

    /// The save then gets an event with the first revision, or with a low count. Every device takes
    /// an event with the first revision for one that the baseline includes, and never merges it.
    @Test("A number of the new event cannot be read: the save is recorded as before, and the position is refused", arguments: ["OR e.type = ?)", "MAX(globalCount)"])
    func eventNumberUnreadable(query: String) async throws {
        try await start()
        let database = try #require(a.eventStore.database)
        let own = try #require(a.eventStore.persistentStoreIdentifier)
        nonisolated(unsafe) var failed = 0
        database.stepResultForTesting = { sql in
            guard sql.contains(query) else { return nil }
            failed += 1
            return SQLITE_IOERR
        }
        add("lost", to: stack.context1)
        database.stepResultForTesting = nil

        #expect(failed == 1)
        let event = try #require(try a.eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: own).max { $0.id < $1.id })
        #expect(try a.eventStore.fetchObjectChanges(eventId: event.id).count == 1)
        let revision = try #require(try a.eventStore.fetchEventRevision(eventId: event.id)).revisionNumber
        #expect((revision == 0) == (query != "MAX(globalCount)"))
        #expect((event.globalCount == 0) == (query == "MAX(globalCount)"))
        await expectRefused(a)
        try await stack.syncChangesAndSuppressRebase()
        await expectRefused(a)
    }

    @Test("An attach stops when the last revision cannot be read, and in a new event store there is none")
    func importCannotReadLastRevision() async throws {
        let store = a.eventStore
        try store.prepareNewEventStore()
        #expect(store.lastRevisionSaved == -1)
        let importer = PersistentStoreImporter(persistentStoreAtPath: stack.testStoreURL1.path, managedObjectModel: stack.model1, eventStore: store)
        importer.importPersistentStoreData = false
        let database = try #require(store.database)
        database.stepResultForTesting = { $0.contains("OR e.type = ?)") ? SQLITE_IOERR : nil }
        await #expect(throws: SQLiteError.self) { try await importer.performImport() }
        database.stepResultForTesting = nil
        #expect(try store.fetchBaselineEvents().isEmpty)

        try store.prepareNewEventStore()
        try await importer.performImport()
        #expect(store.lastRevisionSaved == 0)
        #expect(!store.hasUnrecordedSave)
        try store.removeEventStore()
    }

    // MARK: Changes that the app makes during a merge

    /// The delegate of device 1. In the reparation context of a merge it adds "repaired", or
    /// changes or deletes "a".
    private final class Repairing: NSObject, CoreDataEnsembleDelegate, @unchecked Sendable {
        let context: NSManagedObjectContext
        let afterFailedSave: Bool
        /// Nil: it changes nothing.
        var change: ObjectChangeType? = .insert
        var givesIdentifier = true
        var beforeRecording: (() -> Void)?
        private(set) var repairs = 0

        init(context: NSManagedObjectContext, afterFailedSave: Bool) {
            self.context = context
            self.afterFailedSave = afterFailedSave
        }

        private func repair(in reparationContext: NSManagedObjectContext) {
            repairs += 1
            reparationContext.performAndWait {
                let fetch = NSFetchRequest<NSManagedObject>(entityName: "Parent")
                fetch.predicate = NSPredicate(format: "name == 'a'")
                let existing = try? reparationContext.fetch(fetch).first
                switch change {
                case .insert: NSEntityDescription.insertNewObject(forEntityName: "Parent", into: reparationContext).setValue("repaired", forKey: "name")
                case .update: existing?.setValue(5.0, forKey: "doubleProperty")
                case .delete: existing.map(reparationContext.delete)
                case nil: break
                }
            }
            beforeRecording?()
        }

        func coreDataEnsemble(_ ensemble: CoreDataEnsemble, shouldSaveMergedChangesIn savingContext: NSManagedObjectContext, reparationContext: NSManagedObjectContext) -> Bool {
            guard repairs == 0 else { return true }
            if afterFailedSave {
                // This value fails the validation of the save.
                savingContext.performAndWait { savingContext.insertedObjects.first?.setValue(-1, forKey: "invalidatingAttribute") }
            } else {
                repair(in: reparationContext)
            }
            return true
        }

        func coreDataEnsemble(_ ensemble: CoreDataEnsemble, didFailToSaveMergedChangesIn savingContext: NSManagedObjectContext, error: Error, reparationContext: NSManagedObjectContext) -> Bool {
            var id: NSManagedObjectID?
            savingContext.performAndWait { id = savingContext.insertedObjects.first?.objectID }
            reparationContext.performAndWait {
                if let id { try? reparationContext.existingObject(with: id).setValue(0, forKey: "invalidatingAttribute") }
            }
            repair(in: reparationContext)
            return true
        }

        func coreDataEnsemble(_ ensemble: CoreDataEnsemble, didSaveMergeChangesWith notification: Notification) {
            nonisolated(unsafe) let notification = notification
            context.performAndWait { context.mergeChanges(fromContextDidSave: notification) }
        }

        func coreDataEnsemble(_ ensemble: CoreDataEnsemble, globalIdentifiersForManagedObjects objects: [NSManagedObject]) -> [String] {
            givesIdentifier ? objects.map { $0.value(forKey: "name") as! String } : []
        }
    }

    enum Reparation: CaseIterable, Sendable { case healthy, noIdentifier, insertRefused, updateRefused, deleteRefused, eventRefused }

    /// The merge event stays incomplete.
    private static let refuseMergeEvent = "CREATE TRIGGER fault BEFORE UPDATE OF type ON events WHEN NEW.type = \(StoreModificationEventType.merge.rawValue) BEGIN SELECT RAISE(ABORT, 'test fault'); END"

    @Test("A change by the app during a merge is not recorded: the merge completes as before, and the position is refused", arguments: Reparation.allCases, [false, true])
    func reparation(_ reparation: Reparation, afterFailedSave: Bool) async throws {
        try await start()
        let database = try #require(a.eventStore.database)
        let delegate = Repairing(context: stack.context1, afterFailedSave: afterFailedSave)
        delegate.givesIdentifier = reparation != .noIdentifier
        switch reparation {
        case .updateRefused: delegate.change = .update
        case .deleteRefused: delegate.change = .delete
        case .healthy, .noIdentifier, .insertRefused, .eventRefused: break
        }
        if reparation == .eventRefused {
            delegate.beforeRecording = { try? database.execute(Self.refuseMergeEvent) }
        } else if reparation != .healthy && reparation != .noIdentifier, let type = delegate.change?.rawValue {
            delegate.beforeRecording = {
                try? database.execute("CREATE TRIGGER fault BEFORE INSERT ON object_changes WHEN NEW.type = \(type) BEGIN SELECT RAISE(ABORT, 'test fault'); END")
            }
        }
        a.delegate = delegate
        add("c", to: stack.context2)
        try await stack.syncEnsembleAndSuppressRebase(b)
        let merges = try a.eventStore.fetchEvents(types: [.merge], persistentStoreIdentifier: a.eventStore.persistentStoreIdentifier).count

        try await stack.syncEnsembleAndSuppressRebase(a)
        try database.execute("DROP TRIGGER IF EXISTS fault")

        #expect(delegate.repairs == 1)
        #expect(try a.eventStore.fetchEvents(types: [.merge], persistentStoreIdentifier: a.eventStore.persistentStoreIdentifier).count == merges + (reparation == .eventRefused ? 0 : 1))
        let expected: Set<String> = switch delegate.change {
        case .insert: ["a", "b", "c", "repaired"]
        case .update, nil: ["a", "b", "c"]
        case .delete: ["b", "c"]
        }
        #expect(names(stack.context1) == expected)
        if reparation == .healthy {
            #expect(try metadata()[Self.flagKey] == nil)
            _ = try await a.syncPosition()
        } else {
            await expectRefused(a)
            #expect(try metadata()[Self.flagKey] as? Bool == true)
        }
        try await stack.syncEnsembleAndSuppressRebase(a)
        if reparation != .healthy { await expectRefused(a) }
        try await stack.syncEnsembleAndSuppressRebase(b)
        #expect(names(stack.context2).contains("repaired") == (reparation == .healthy))
    }

    /// The next merge does the same work again, and nothing is missing in the history.
    @Test("A merge event that stays incomplete, without changes by the app, is no unrecorded save")
    func incompleteMergeEvent() async throws {
        try await start()
        let database = try #require(a.eventStore.database)
        let delegate = Repairing(context: stack.context1, afterFailedSave: false)
        delegate.change = nil
        delegate.beforeRecording = { try? database.execute(Self.refuseMergeEvent) }
        a.delegate = delegate
        add("c", to: stack.context2)
        try await stack.syncEnsembleAndSuppressRebase(b)
        try await stack.syncEnsembleAndSuppressRebase(a)
        try database.execute("DROP TRIGGER fault")
        #expect(try a.eventStore.fetchEvents(types: [.incomplete], persistentStoreIdentifier: a.eventStore.persistentStoreIdentifier).count == 1)
        #expect(try metadata()[Self.flagKey] == nil)

        try await stack.syncEnsembleAndSuppressRebase(a)
        #expect(names(stack.context1) == ["a", "b", "c"])
        let positionOfB = try await b.syncPosition()
        #expect(try await a.hasMerged(positionOfB))
        _ = try await a.syncPosition()
    }

    @Test("A builder whose transaction cannot start does not have all changes", arguments: [ObjectChangeType.insert, .update, .delete])
    func transactionRefused(type: ObjectChangeType) async throws {
        try await start()
        let database = try #require(a.eventStore.database)
        let builder = EventBuilder(eventStore: a.eventStore)
        builder.ensemble = a
        _ = builder.makeNewEvent(ofType: .save)
        #expect(builder.hasAllChanges)
        let parent = try #require(stack.fetchParents(in: stack.context1).first)
        // A transaction cannot start inside one that is open.
        try database.execute("BEGIN")
        switch type {
        case .insert: builder.addChangesForInsertedObjects([parent], objectsAreSaved: true, useGlobalIdentifiersInEventStore: false, in: stack.context1)
        case .update: builder.addChangesForUpdatedObjects([parent], in: stack.context1, options: [], propertyChangeValuesByObjectID: [:])
        case .delete: builder.addChangesForDeletedObjects([parent], in: stack.context1)
        }
        try database.execute("ROLLBACK")
        #expect(!builder.hasAllChanges)
    }

    @Test("A healthy device: no new key in the metadata file, and the position can be read")
    func healthy() async throws {
        try await start()
        add("c", to: stack.context1)
        stack.context1.delete(try #require(stack.fetchParent(named: "a", in: stack.context1)))
        stack.save(stack.context1)
        #expect(try Set(metadata().keys) == ["persistentStoreIdentifier", "cloudFileSystemIdentity", "needsFullIntegration", "incompleteMandatoryEventIdentifiers",
                                             "verifiesStoreRegistrationInCloud", "identifierOfBaselineUsedToConstructStore"])
        _ = try await a.syncPosition()
    }

    // MARK: How long it lasts

    @Test("Refused after two launches and healthy saves, until a new attach, which records the object", arguments: [Fault.commit, .insert, .identifiers])
    func lastsUntilAttach(fault: Fault) async throws {
        try await start()
        try saveRefused(by: fault)
        add("later", to: stack.context1)
        await expectRefused(a)
        #expect(try metadata()[Self.flagKey] as? Bool == true)

        for launch in 1...2 {
            try #require(stack.reopenEnsemble1() != nil)
            #expect(try metadata()[Self.flagKey] as? Bool == true, "the launch itself writes the file")
            await expectRefused(a)
            add("launch\(launch)", to: stack.context1)
            try await stack.syncEnsembleAndSuppressRebase(a)
            await expectRefused(a)
        }
        #expect(stack.detachErrors.isEmpty)

        try await a.detachPersistentStore()
        try await a.attachPersistentStore()
        #expect(try metadata()[Self.flagKey] == nil)
        try await stack.syncChangesAndSuppressRebase()
        let position = try await a.syncPosition()
        try await stack.syncEnsembleAndSuppressRebase(b)
        #expect(try await b.hasMerged(position))
        #expect(names(stack.context1) == ["a", "b", "lost", "later", "launch1", "launch2"])
        #expect(names(stack.context2) == names(stack.context1))
    }

    /// The event has the type of a complete one, so the launch removes the mark and stays
    /// attached. Only the flag tells, and it must be on the disk before the event is.
    @Test("Killed right after the commit of an event that lacks an object: refused after the launch")
    func killedAfterIncompleteEvent() async throws {
        try await start()
        let file = metadataFile
        nonisolated(unsafe) var fileWithMark: Data?
        let database = try #require(a.eventStore.database)
        database.afterStatementForTesting = {
            // The last one kept is the file as it is right after the commit of the event.
            let marks = NSDictionary(contentsOfFile: file)?["incompleteMandatoryEventIdentifiers"] as? [String] ?? []
            if !marks.isEmpty { fileWithMark = FileManager.default.contents(atPath: file) }
        }
        #expect(try saveRefused(by: .insert) == 1)
        database.afterStatementForTesting = nil
        a.dismantle()
        try #require(fileWithMark).write(to: URL(fileURLWithPath: file), options: .atomic)
        #expect(try marks().count == 1)

        try #require(stack.reopenEnsemble1() != nil)
        await expectRefused(a)
        #expect(try marks().isEmpty)
        #expect(stack.detachErrors.isEmpty)
    }

    // MARK: The metadata file cannot be written either

    @Test("The flag cannot be written: refused for the rest of the launch, and a later write saves it")
    func flagNotWritten() async throws {
        try await start()
        try await withUnwritableMetadata {
            try saveRefused(by: .commit)
            await expectRefused(a)
            try await stack.syncEnsembleAndSuppressRebase(a)
            await expectRefused(a)
        }
        #expect(try metadata()[Self.flagKey] == nil)
        await expectRefused(a)

        add("later", to: stack.context1)
        #expect(try metadata()[Self.flagKey] as? Bool == true)
        try #require(stack.reopenEnsemble1() != nil)
        await expectRefused(a)
    }

    /// Launches device 1 after a save that was refused, with no write of the metadata file from
    /// `isMarkWritten` on: before the save, or after its mark was written.
    private func relaunchAfterUnwrittenFlag(_ fault: Fault, isMarkWritten: Bool) async throws {
        try await start()
        let folder = (metadataFile as NSString).deletingLastPathComponent
        func setWritable(_ writable: Bool) throws {
            try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: folder)
        }
        defer { try? setWritable(true) }
        // Posted right after the mark is written.
        let token = NotificationCenter.default.addObserver(forName: .monitoredManagedObjectContextDidSave, object: stack.context1, queue: nil) { _ in
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        }
        defer { NotificationCenter.default.removeObserver(token) }
        if !isMarkWritten { try setWritable(false) }
        try saveRefused(by: fault)
        await expectRefused(a)
        #expect(try marks().count == (isMarkWritten ? 1 : 0))
        #expect(try metadata()[Self.flagKey] == nil)

        a.dismantle()
        try setWritable(true)
        try #require(stack.reopenEnsemble1() != nil)
    }

    @Test("The flag cannot be written, and the save has its mark on the disk and no event: the next launch detaches")
    func markWithoutFlagDetaches() async throws {
        try await relaunchAfterUnwrittenFlag(.commit, isMarkWritten: true)
        for _ in 0..<800 where a.isAttached { try await Task.sleep(nanoseconds: 25_000_000) }
        #expect(!a.isAttached)
        // Takes its turn after the detach, which reports its error as its last step.
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await a.syncPosition() }
        #expect(stack.detachErrors.first as? EnsembleError == .dataCorruptionDetected)
    }

    /// Two gaps that stay, written down so that a change of them is seen. Nothing on the disk
    /// tells the next launch about the save: its mark was never written, or the launch takes the
    /// event for a complete one.
    @Test("A gap: nothing about the save reached the metadata file, and the next launch does not know of it", arguments: [(Fault.commit, false), (.insert, false), (.insert, true)])
    func gapAfterRelaunch(fault: Fault, isMarkWritten: Bool) async throws {
        try await relaunchAfterUnwrittenFlag(fault, isMarkWritten: isMarkWritten)
        // The launch decides on a detach while the ensemble is made, by the marks that are left.
        #expect(a.eventStore.incompleteMandatoryEventIdentifiers.isEmpty)
        #expect(a.isAttached)
        #expect(names(stack.context1).contains("lost"))
        _ = try await a.syncPosition()
    }
}
}
