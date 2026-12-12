import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {

/// A merge that replaces an object (the events delete it and make it again) points the
/// object's identifier at the new object before the persistent store save. When the save
/// does not happen, the identifier must get its old object back. If it does not, the next
/// merge makes a second object and the old one stays for good: found by the random runs of
/// `RandomFleetTests` with refused merges, and the same in Ensembles 2.
@Suite("UnfinishedMergeAddress", .serialized)
@MainActor
struct UnfinishedMergeAddressTests {
    let stack = SyncTestStack()

    enum Shape: String, CaseIterable, Sendable {
        /// Device 1 makes and deletes the object; device 2 makes it after.
        case madeAndDeletedThere
        /// Both have it by sync; both delete it; device 2 makes it again.
        case deletedOnBothMadeAgainHere
    }

    /// The ways a merge ends without its save.
    enum Stop: String, CaseIterable, Sendable {
        case delegateRefuses
        case appSavesDuringMerge
    }

    // MARK: Helpers

    private var eventStore2: EventStore { stack.ensemble2.eventStore }

    private func identifier(_ name: String) throws -> GlobalIdentifier {
        try #require(try eventStore2.fetchGlobalIdentifier(globalIdentifier: name, nameOfEntity: "Parent"))
    }

    private func address(of name: String, _ run: FleetRun) throws -> String {
        try #require(run.parent(name, 2)).objectID.uriRepresentation().absoluteString
    }

    /// The address of an object that a context made and never saved: what a killed merge leaves.
    private func addressOfUnsavedObject() throws -> String {
        let scratch = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        nonisolated(unsafe) var uri = ""
        nonisolated(unsafe) var failure: Error?
        let coordinator = try #require(stack.context2.persistentStoreCoordinator)
        scratch.performAndWait {
            scratch.persistentStoreCoordinator = coordinator
            let object = NSEntityDescription.insertNewObject(forEntityName: "Parent", into: scratch)
            do {
                try scratch.obtainPermanentIDs(for: [object])
                uri = object.objectID.uriRepresentation().absoluteString
            } catch { failure = error }
            scratch.reset()
        }
        if let failure { throw failure }
        return uri
    }

    private func arrange(_ shape: Shape, _ run: FleetRun) async throws {
        try await stack.attachStores()
        try await run.sync(1); try await run.sync(2)
        switch shape {
        case .madeAndDeletedThere:
            run.make("p0", on: 1); run.save(1)
            run.delete(["p0"], on: 1); run.save(1)
            run.make("p0", on: 2, value: 302); run.save(2)
        case .deletedOnBothMadeAgainHere:
            run.make("p0", on: 1); run.save(1)
            try await run.sync(1); try await run.sync(2)
            run.delete(["p0"], on: 1); run.save(1)
            run.delete(["p0"], on: 2); run.save(2)
            run.make("p0", on: 2, value: 302); run.save(2)
        }
        try await run.sync(1)
    }

    /// A full replay of all events must change nothing on either device.
    private func expectFullIntegrationChangesNothing(_ run: FleetRun) async throws {
        let before = [run.state(1), run.state(2)]
        stack.ensemble1.eventStore.needsFullIntegration = true
        stack.ensemble2.eventStore.needsFullIntegration = true
        try await run.rounds(3)
        #expect([run.state(1), run.state(2)] == before)
    }

    // MARK: A merge that ends without its save, in the process

    @Test("An object replaced by a merge that did not save is not made twice", arguments: Shape.allCases, Stop.allCases)
    func mergeWithoutSave(shape: Shape, stop: Stop) async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await arrange(shape, run)
        let own = try address(of: "p0", run)

        switch stop {
        case .delegateRefuses:
            stack.shouldFailMerge = true
            await #expect(throws: (any Error).self) { try await run.sync(2) }
            stack.shouldFailMerge = false

            // Right after the failed merge, before any other merge: the identifier has its
            // object back, and the record is gone
            #expect(run.state(2) == "p0=302")
            #expect(try identifier("p0").storeURI == own)
            #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)

            try await run.sync(2)

        case .appSavesDuringMerge:
            // The app saves one time while the merge waits for the delegate. The sync tries
            // the merge again by itself.
            let ensemble2 = stack.ensemble2
            let coordinator = try #require(stack.context2.persistentStoreCoordinator)
            nonisolated(unsafe) var saves = 0
            stack.shouldSaveBlock = { ensemble, _, _ in
                guard ensemble === ensemble2, saves == 0 else { return }
                saves += 1
                let other = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
                other.performAndWait {
                    other.persistentStoreCoordinator = coordinator
                    NSEntityDescription.insertNewObject(forEntityName: "Parent", into: other).setValue("bystander", forKey: "name")
                    try? other.save()
                }
            }
            try await run.sync(2)
            stack.shouldSaveBlock = nil
            #expect(saves == 1)
        }

        // One object, not two
        #expect(run.names(2).filter { $0 == "p0" } == ["p0"])
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)

        try await run.rounds(4)
        #expect(run.devicesAreEqual, "\(run.story)")
        #expect(run.names(1).filter { $0 == "p0" } == ["p0"])
        try await expectFullIntegrationChangesNothing(run)
    }

    /// A known limit, pinned so that a change to it is seen. While the merge waits for the
    /// delegate, the identifier points at the new, unsaved object, so the app's save of the
    /// old object finds no identifier and is not recorded. The merge is then abandoned
    /// (`saveOccurredDuringMerge`) and tried again, and the old object, with the app's
    /// change, is replaced. The devices end equal; the change is lost. Task in kb/TASKS.md.
    @Test("The app changes the replaced object during the merge: devices end equal, the change is lost")
    func appChangesReplacedObjectDuringMerge() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await arrange(.madeAndDeletedThere, run)

        let ensemble2 = stack.ensemble2
        let coordinator = try #require(stack.context2.persistentStoreCoordinator)
        nonisolated(unsafe) var saves = 0
        stack.shouldSaveBlock = { ensemble, _, _ in
            guard ensemble === ensemble2, saves == 0 else { return }
            saves += 1
            let other = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            other.performAndWait {
                other.persistentStoreCoordinator = coordinator
                let fetch = NSFetchRequest<NSManagedObject>(entityName: "Parent")
                fetch.predicate = NSPredicate(format: "name == %@", "p0")
                (try? other.fetch(fetch))?.first?.setValue(999.0, forKey: "doubleProperty")
                try? other.save()
            }
        }
        try await run.sync(2)
        stack.shouldSaveBlock = nil
        #expect(saves == 1)
        stack.context2.performAndWait { stack.context2.refreshAllObjects() }

        try await run.rounds(4)
        #expect(run.state(2) == "p0=302")
        #expect(run.devicesAreEqual, "\(run.story)")
        #expect(run.names(2).filter { $0 == "p0" } == ["p0"])
        try await expectFullIntegrationChangesNothing(run)
    }

    // MARK: A merge that was killed

    @Test("Killed before the save: the next merge gives the identifier its object back")
    func killedBeforeTheSave() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2, value: 5); run.save(2)
        try await run.rounds(2, first: 2)
        let own = try address(of: "p0", run)
        let row = try identifier("p0")
        #expect(row.storeURI == own)

        // What the killed merge left: the identifier points at an object that was never
        // saved, and the event store holds the address it had before
        let unsaved = try addressOfUnsavedObject()

        // One transaction: after the first of the two writes, a second connection sees
        // neither. A kill there leaves the identifier as it was.
        let path0 = (eventStore2.pathToEventStoreRootDirectory as NSString).appendingPathComponent("eventstore.db")
        let onlooker = try SQLiteDatabase(path: path0)
        let database = try #require(eventStore2.database)
        nonisolated(unsafe) var seenBetween: [[[SQLiteValue]]] = []
        nonisolated(unsafe) var statements = 0
        database.afterStatementForTesting = {
            // 1 is BEGIN, 2 is the first write (the record), 3 is the second (the address)
            statements += 1
            guard statements == 2 else { return }
            seenBetween.append((try? onlooker.query("SELECT storeURI FROM global_identifiers WHERE id = ?", bindings: [.integer(row.id)])) ?? [])
            seenBetween.append((try? onlooker.query("SELECT COUNT(*) FROM replaced_store_uris")) ?? [])
        }
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: unsaved)])
        database.afterStatementForTesting = nil
        onlooker.close()
        #expect(statements == 4, "BEGIN, two writes, COMMIT")
        #expect(seenBetween == [[[.text(own)]], [[.integer(0)]]])

        // A second connection sees both writes
        let path = (eventStore2.pathToEventStoreRootDirectory as NSString).appendingPathComponent("eventstore.db")
        let other = try SQLiteDatabase(path: path)
        #expect(try other.query("SELECT storeURI FROM global_identifiers WHERE id = ?", bindings: [.integer(row.id)]) == [[.text(unsaved)]])
        #expect(try other.query("SELECT globalIdentifierId, storeURI FROM replaced_store_uris") == [[.integer(row.id), .text(own)]])
        other.close()

        // Device 1 changes the object. Device 2's merge must change its one object.
        run.set("p0", to: 77, on: 1); run.save(1)
        try await run.sync(1)
        try await run.sync(2)

        #expect(run.state(2) == "p0=77")
        #expect(try identifier("p0").storeURI == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
        try await run.rounds(2)
        #expect(run.devicesAreEqual, "\(run.story)")
        try await expectFullIntegrationChangesNothing(run)
    }

    @Test("Killed after the save: the identifier keeps the new object")
    func killedAfterTheSave() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2, value: 5); run.save(2)
        try await run.rounds(2, first: 2)
        let own = try address(of: "p0", run)
        let row = try identifier("p0")

        // What a kill between the save and the end of the record leaves: the identifier
        // points at the saved object, and the record names one that is gone
        let gone = try addressOfUnsavedObject()
        try eventStore2.updateGlobalIdentifierStoreURI(id: row.id, storeURI: gone)
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: own)])
        #expect(try eventStore2.fetchReplacedStoreURIs().map(\.replacedStoreURI) == [gone])

        run.set("p0", to: 77, on: 1); run.save(1)
        try await run.sync(1)
        try await run.sync(2)

        #expect(run.state(2) == "p0=77")
        #expect(try identifier("p0").storeURI == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }

    @Test("The old and the new object both exist: the identifier keeps the new one")
    func bothExist() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2); run.make("p1", on: 2); run.save(2)
        let p0 = try identifier("p0")
        let other = try address(of: "p1", run)

        // The record names p0's own object, which exists. The identifier points at another
        // object that exists too (the app's save can do that: `EventBuilder` points an
        // identifier at the object the app inserted under it).
        try eventStore2.updateGlobalIdentifierStoreURI(id: try identifier("p1").id, storeURI: nil)
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: p0.id, storeURI: other)])
        #expect(try eventStore2.fetchReplacedStoreURIs().count == 1)

        try await run.sync(2)

        #expect(try identifier("p0").storeURI == other)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }

    @Test("Neither the old nor the new object exists: the identifier keeps its address")
    func neitherExists() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2); run.save(2)
        let p0 = try identifier("p0")

        let gone = try addressOfUnsavedObject()
        let unsaved = try addressOfUnsavedObject()
        try eventStore2.updateGlobalIdentifierStoreURI(id: p0.id, storeURI: gone)
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: p0.id, storeURI: unsaved)])

        try await run.sync(2)

        #expect(try identifier("p0").storeURI == unsaved)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }

    @Test("Killed before the save: the address is back at launch, and the app's change is recorded")
    func killedThenLaunched() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 1, value: 5); run.save(1)
        try await run.rounds(2)
        let own = try #require(run.parent("p0", 1)).objectID.uriRepresentation().absoluteString
        let row = try #require(try stack.ensemble1.eventStore.fetchGlobalIdentifier(globalIdentifier: "p0", nameOfEntity: "Parent"))

        // What the killed merge left on device 1
        let scratch = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        let coordinator = try #require(stack.context1.persistentStoreCoordinator)
        nonisolated(unsafe) var unsaved = ""
        scratch.performAndWait {
            scratch.persistentStoreCoordinator = coordinator
            let object = NSEntityDescription.insertNewObject(forEntityName: "Parent", into: scratch)
            try? scratch.obtainPermanentIDs(for: [object])
            unsaved = object.objectID.uriRepresentation().absoluteString
            scratch.reset()
        }
        try stack.ensemble1.eventStore.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: unsaved)])

        // The app starts again. No sync yet.
        let relaunched = try #require(stack.reopenEnsemble1())
        run.use(.bothNew)
        var waited = 0
        while try !relaunched.eventStore.fetchReplacedStoreURIs().isEmpty, waited < 1000 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        #expect(try relaunched.eventStore.fetchReplacedStoreURIs().isEmpty)
        #expect(try relaunched.eventStore.fetchGlobalIdentifier(id: row.id)?.storeURI == own)

        // The app changes the object before any merge. The change must reach device 2.
        run.set("p0", to: 9, on: 1); run.save(1)
        try await run.rounds(3)
        #expect(run.state(1) == "p0=9")
        #expect(run.state(2) == "p0=9")
    }

    // MARK: The launch restore reads the store, and nothing more

    /// A model that the store of device 2 does not open without a migration.
    private func modelWithOneMoreAttribute() throws -> NSManagedObjectModel {
        let model = try #require(stack.model2.copy() as? NSManagedObjectModel)
        let attribute = NSAttributeDescription()
        attribute.name = "addedLater"
        attribute.attributeType = .stringAttributeType
        attribute.isOptional = true
        try #require(model.entitiesByName["Parent"]).properties.append(attribute)
        return model
    }

    @Test("At launch a store that needs a migration is not opened: the record stays, and the next merge restores")
    func launchDoesNotMigrateTheStore() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2, value: 5); run.save(2)
        let own = try address(of: "p0", run)
        let row = try identifier("p0")
        let unsaved = try addressOfUnsavedObject()
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: unsaved)])

        // The app has a new model version, and asks for an automatic migration. The
        // ensemble is made before the app has migrated its store.
        let newModel = try modelWithOneMoreAttribute()
        let atLaunch = EventIntegrator(storeURL: stack.testStoreURL2, managedObjectModel: newModel, eventStore: eventStore2)
        atLaunch.persistentStoreOptions = [NSMigratePersistentStoresAutomaticallyOption: true, NSInferMappingModelAutomaticallyOption: true]
        try atLaunch.restoreStoreURIsReplacedByKilledMerge()

        // The store is as it was: the old model opens it, the new one does not
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: stack.testStoreURL2, options: nil)
        #expect(stack.model2.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata))
        #expect(!newModel.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata))
        // Nothing was judged: the record is there and the identifier is untouched
        #expect(try eventStore2.fetchReplacedStoreURIs().map(\.replacedStoreURI) == [own])
        #expect(try identifier("p0").storeURI == unsaved)

        // The next merge restores. (Here it is device 2's own merge, with the model the
        // store has: a merge that migrates first is not shown.)
        try await run.sync(2)
        #expect(try identifier("p0").storeURI == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }

    @Test("At launch the store is opened read-only, and the identifier gets its object back")
    func launchReadsTheStoreReadOnly() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2, value: 5); run.save(2)
        let own = try address(of: "p0", run)
        let row = try identifier("p0")
        let unsaved = try addressOfUnsavedObject()
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: unsaved)])

        // The app asks for a migration. The store needs none, so the check lets the open
        // go on: only the read-only open is left to keep the store as it is.
        let atLaunch = EventIntegrator(storeURL: stack.testStoreURL2, managedObjectModel: stack.model2, eventStore: eventStore2)
        atLaunch.persistentStoreOptions = [NSMigratePersistentStoresAutomaticallyOption: true, NSInferMappingModelAutomaticallyOption: true]
        nonisolated(unsafe) var opened: [Bool] = []
        atLaunch.didOpenStoreAtLaunchForTesting = { opened.append($0) }
        try atLaunch.restoreStoreURIsReplacedByKilledMerge()

        #expect(opened == [true], "one open, read-only")
        #expect(try identifier("p0").storeURI == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)

        // No record: the store is not opened at all
        try atLaunch.restoreStoreURIsReplacedByKilledMerge()
        #expect(opened == [true])
    }

    @Test("At launch a store file that is not there is not made: the record stays")
    func launchDoesNotMakeAStore() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2, value: 5); run.save(2)
        let own = try address(of: "p0", run)
        let row = try identifier("p0")
        let unsaved = try addressOfUnsavedObject()
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: unsaved)])

        // The ensemble is made before the app has made its store
        let notThere = stack.testStoreURL2.deletingLastPathComponent().appendingPathComponent("not-there-\(UUID().uuidString).sqlite")
        let atLaunch = EventIntegrator(storeURL: notThere, managedObjectModel: stack.model2, eventStore: eventStore2)
        try atLaunch.restoreStoreURIsReplacedByKilledMerge()

        #expect(!FileManager.default.fileExists(atPath: notThere.path))
        // An empty store would have read as "neither object exists", and the record
        // would be gone with nothing given back
        #expect(try eventStore2.fetchReplacedStoreURIs().map(\.replacedStoreURI) == [own])
        #expect(try identifier("p0").storeURI == unsaved)
    }

    // MARK: More identifiers than one transaction holds

    @Test("501 replaced objects: a second connection sees whole groups of 500 only, and all get their objects back")
    func moreThanOneTransaction() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        let names = (0...500).map { "q\($0)" }
        for name in names { run.make(name, on: 2) }
        run.save(2)
        let rows = try names.map { try identifier($0) }
        let own = try names.map { try address(of: $0, run) }
        #expect(Set(own).count == 501)

        // 501 objects that a merge made and never saved
        let scratch = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        let coordinator = try #require(stack.context2.persistentStoreCoordinator)
        nonisolated(unsafe) var unsaved: [String] = []
        scratch.performAndWait {
            scratch.persistentStoreCoordinator = coordinator
            let objects = names.map { _ in NSEntityDescription.insertNewObject(forEntityName: "Parent", into: scratch) }
            try? scratch.obtainPermanentIDs(for: objects)
            unsaved = objects.map { $0.objectID.uriRepresentation().absoluteString }
            scratch.reset()
        }
        #expect(Set(unsaved).count == 501 && Set(unsaved).isDisjoint(with: own))
        let replacements = zip(rows, unsaved).map { (id: $0.id, storeURI: $1) }

        // After every statement a second connection counts the records. It sees what a
        // kill at that point leaves.
        let path = (eventStore2.pathToEventStoreRootDirectory as NSString).appendingPathComponent("eventstore.db")
        let onlooker = try SQLiteDatabase(path: path)
        let database = try #require(eventStore2.database)
        nonisolated(unsafe) var recordCounts: [Int64] = []
        nonisolated(unsafe) var atFirstCommit: [[[SQLiteValue]]] = []
        database.afterStatementForTesting = {
            guard case .integer(let count)? = (try? onlooker.query("SELECT COUNT(*) FROM replaced_store_uris"))?.first?.first else { return }
            guard count != recordCounts.last else { return }
            recordCounts.append(count)
            guard count == 500 else { return }
            // How many identifiers have their new address, and the address of the last one
            atFirstCommit.append((try? onlooker.query("SELECT COUNT(*) FROM global_identifiers g JOIN replaced_store_uris r ON r.globalIdentifierId = g.id WHERE g.storeURI != r.storeURI")) ?? [])
            atFirstCommit.append((try? onlooker.query("SELECT storeURI FROM global_identifiers WHERE id = ?", bindings: [.integer(rows[500].id)])) ?? [])
        }
        try eventStore2.replaceGlobalIdentifierStoreURIs(replacements)
        database.afterStatementForTesting = nil
        onlooker.close()

        // Never a part of a group: each identifier's two writes are in one transaction
        #expect(recordCounts == [0, 500, 501])
        // A kill after the first group: 500 identifiers with a record and the new
        // address, and the last identifier as it was
        #expect(atFirstCommit == [[[.integer(500)]], [[.text(own[500])]]])

        // All 501: the next merge gives every identifier its object back
        try await run.sync(2)
        #expect(try names.map { try identifier($0).storeURI } == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)

        // What the kill after the first group leaves: the same
        try eventStore2.replaceGlobalIdentifierStoreURIs(Array(replacements.prefix(500)))
        #expect(try eventStore2.fetchReplacedStoreURIs().count == 500)
        try await run.sync(2)
        #expect(try names.map { try identifier($0).storeURI } == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
        #expect(run.names(2).count == 501)
    }

    // MARK: The record itself

    @Test("The record keeps the first address replaced, and a new identifier has no record")
    func recordKeepsFirstAddress() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2); run.save(2)
        let own = try address(of: "p0", run)
        let row = try identifier("p0")

        let first = try addressOfUnsavedObject()
        let second = try addressOfUnsavedObject()
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: first)])
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: second)])
        // The same address again is not a replacement
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: row.id, storeURI: second)])

        let records = try eventStore2.fetchReplacedStoreURIs()
        #expect(records.map(\.replacedStoreURI) == [own])
        #expect(records.map(\.currentStoreURI) == [second])

        // An identifier with no object yet: nothing to keep
        let newIDs = try eventStore2.insertGlobalIdentifiers([(globalIdentifier: "fresh", nameOfEntity: "Parent", storeURI: nil)])
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: newIDs[0], storeURI: first)])
        #expect(try eventStore2.fetchReplacedStoreURIs().count == 1)
        #expect(try eventStore2.fetchGlobalIdentifier(id: newIDs[0])?.storeURI == first)

        try eventStore2.settleReplacedStoreURIs(restoring: [(id: row.id, currentStoreURI: second)])
        #expect(try identifier("p0").storeURI == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }

    @Test("An address that changed after it was read is not given back")
    func addressChangedSinceRead() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2); run.make("p1", on: 2); run.save(2)
        let p0 = try identifier("p0")
        let other = try address(of: "p1", run)

        let unsaved = try addressOfUnsavedObject()
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: p0.id, storeURI: unsaved)])
        // The restore read `unsaved` and found no object. Before it writes, the app's save
        // points the identifier at another object.
        try eventStore2.updateGlobalIdentifierStoreURI(id: try identifier("p1").id, storeURI: nil)
        try eventStore2.updateGlobalIdentifierStoreURI(id: p0.id, storeURI: other)

        try eventStore2.settleReplacedStoreURIs(restoring: [(id: p0.id, currentStoreURI: unsaved)])
        #expect(try identifier("p0").storeURI == other)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }

    @Test("An address that another identifier has taken is not given back")
    func addressTakenIsNotGivenBack() async throws {
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .never, hold: true))
        try await stack.attachStores()
        run.make("p0", on: 2); run.make("p1", on: 2); run.save(2)
        let own = try address(of: "p0", run)
        let p0 = try identifier("p0")
        let p1 = try identifier("p1")

        let unsaved = try addressOfUnsavedObject()
        try eventStore2.replaceGlobalIdentifierStoreURIs([(id: p0.id, storeURI: unsaved)])
        // Meanwhile the app's save pointed another identifier at the old object
        try eventStore2.updateGlobalIdentifierStoreURI(id: p1.id, storeURI: own)

        try eventStore2.settleReplacedStoreURIs(restoring: [(id: p0.id, currentStoreURI: unsaved)])
        #expect(try identifier("p0").storeURI == unsaved)
        #expect(try identifier("p1").storeURI == own)
        #expect(try eventStore2.fetchReplacedStoreURIs().isEmpty)
    }
}
}
