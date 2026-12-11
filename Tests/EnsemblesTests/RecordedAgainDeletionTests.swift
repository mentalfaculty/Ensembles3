import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// A device that receives a deletion must not record it again as its own when the app's
/// context holds the object and saves after the merge. Core Data leaves the merged deletion
/// as a pending change of that context (`hasChanges` is true, the object is in
/// `deletedObjects`), so the next save reports it to the save monitor. Recorded again, the
/// deletion is concurrent with an object the other device makes again under the same
/// identifier, and can delete that object on both devices.
///
/// The other half of the contract: every deletion the app itself makes is still recorded,
/// including the deletion of an object that was made again after a merged deletion.
///
/// First reported by Massimo Biolcati (2026-12-10), with the `madeAgain` test.
@Suite("RecordedAgainDeletion", .serialized)
@MainActor
struct RecordedAgainDeletionTests {

    let stack = SyncTestStack()

    // MARK: - Helpers

    private func names(_ context: NSManagedObjectContext) -> [String] {
        stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    /// Attaches both devices with name-derived identifiers, and gives both the named parents.
    /// The identifier block is `@Sendable`: the integrator calls it off the main actor for an
    /// object the delegate inserts in the reparation context.
    private func shareParents(named parentNames: [String]) async throws {
        stack.globalIdentifiersBlock = { @Sendable objects in objects.map { $0.value(forKey: "name") as? String ?? "" } }
        try await stack.attachStores()
        for name in parentNames { stack.insertParent(name: name, in: stack.context1) }
        stack.save(stack.context1)
        try await syncAll()
        #expect(names(stack.context2) == parentNames.sorted())
    }

    private func syncAll() async throws {
        for ensemble in [stack.ensemble1, stack.ensemble2, stack.ensemble1, stack.ensemble2, stack.ensemble1] {
            try await stack.syncEnsemble(ensemble)
        }
    }

    private func delete(_ name: String, in context: NSManagedObjectContext) throws {
        context.delete(try #require(stack.fetchParent(named: name, in: context)))
    }

    /// Device 2 deletes the named parent, and device 1 receives the deletion.
    private func deleteOnDevice2AndMergeOnDevice1(_ name: String) async throws {
        try delete(name, in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsemble(stack.ensemble2)
        try await stack.syncEnsemble(stack.ensemble1)
    }

    /// The save events a device recorded itself, and the deletions in them.
    private func ownSaves(_ ensemble: CoreDataEnsemble) throws -> (events: Int, deletions: Int) {
        let eventStore = ensemble.eventStore
        let storeId = try #require(eventStore.persistentStoreIdentifier)
        let events = try eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: storeId)
        let deletions = try events.reduce(0) { count, event in
            count + (try eventStore.fetchObjectChanges(eventId: event.id).filter { $0.type == .delete }.count)
        }
        return (events.count, deletions)
    }

    private func storeURI(ofParent name: String, in ensemble: CoreDataEnsemble) throws -> String? {
        let globalIds = try ensemble.eventStore.fetchGlobalIdentifiers(forIdentifierStrings: [name], withEntityName: "Parent")
        return try #require(globalIds.first ?? nil).storeURI
    }

    // MARK: - The merged deletion is not recorded again

    @Test("An object made again under a deleted identifier stays", arguments: [false, true])
    func madeAgain(firstDeviceSavesAfterTheMerge: Bool) async throws {
        try await shareParents(named: ["work"])

        // Device 1 keeps its object in memory, as a list on screen or a cache does
        let held = stack.fetchParents(in: stack.context1)

        try await deleteOnDevice2AndMergeOnDevice1("work")
        #expect(names(stack.context1).isEmpty)
        // Core Data leaves the merged deletion as a pending change of device 1's context.
        // That is Core Data's behaviour, not asserted here; the save below is what an app does next.
        if firstDeviceSavesAfterTheMerge { stack.save(stack.context1) }

        // Device 2 makes the object again before it has synced again
        stack.insertParent(name: "work", in: stack.context2)
        stack.save(stack.context2)
        for ensemble in [stack.ensemble2, stack.ensemble1, stack.ensemble2, stack.ensemble1, stack.ensemble2] {
            try await stack.syncEnsemble(ensemble)
        }
        withExtendedLifetime(held) {}
        #expect(names(stack.context1) == ["work"])
        #expect(names(stack.context2) == ["work"])
    }

    @Test("A save after a merged deletion records nothing", arguments: [false, true])
    func mergedDeletionIsNotRecorded(fullIntegration: Bool) async throws {
        try await shareParents(named: ["work"])
        let held = stack.fetchParents(in: stack.context1)

        // A full integration builds the store again from the history, and deletes what is left over
        if fullIntegration { stack.ensemble1.eventStore.needsFullIntegration = true }
        try await deleteOnDevice2AndMergeOnDevice1("work")
        #expect(!stack.ensemble1.eventStore.needsFullIntegration)
        let before = try ownSaves(stack.ensemble1)

        // The premise of the whole suite: without a pending deletion this test proves nothing
        #expect(stack.context1.deletedObjects.count == 1)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}

        let after = try ownSaves(stack.ensemble1)
        #expect(after.deletions == before.deletions)
        #expect(after.events == before.events, "no empty save event either")
    }

    // MARK: - Deletions with no delete change: kept as before

    /// Device 2 rebases after its deletion, so the deletion reaches device 1 folded into a
    /// new baseline: no delete change, the object is only absent. Device 1 builds its store
    /// again from that history and deletes the object as one no event holds.
    ///
    /// Such a deletion is deliberately still recorded by the app's save, as in 3.1.3 and
    /// before. "No event holds it" does not prove that every device deletes it (see the
    /// next test), so the store URI is left alone. The cost: for a deletion that arrives
    /// this way, an object made again under the same identifier can still be deleted.
    @Test("A deletion that arrived in a new baseline is still recorded by the app's save")
    func deletionFoldedIntoABaselineIsStillRecorded() async throws {
        try await shareParents(named: ["home", "work"])
        let held = stack.fetchParents(in: stack.context1)

        try delete("work", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsemble(stack.ensemble2)
        try await stack.rebaseEnsemble(stack.ensemble2)
        try await stack.syncEnsemble(stack.ensemble1)
        #expect(names(stack.context1) == ["home"])
        #expect(try storeURI(ofParent: "work", in: stack.ensemble1) != nil)

        let before = try ownSaves(stack.ensemble1)
        #expect(stack.context1.deletedObjects.count == 1)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1) == ["home"])
        #expect(names(stack.context2) == ["home"])
    }

    /// Why the test above keeps the old behaviour. In a full integration with a batched
    /// entity, the delegate inserts an object at an early batch save: the insert is in the
    /// merge event and the object is in the store. Later in the same merge the object is
    /// deleted as one no integrated event holds. Other devices get the insert from the merge
    /// event and nothing that deletes it, except the app's save of the pending deletion.
    @Test("An object the delegate inserted, deleted by the same full integration, is deleted everywhere")
    func delegateInsertSweptByAFullIntegration() async throws {
        try await shareParents(named: ["home"])
        // Device 2 makes a BatchParent, so device 1's merge saves a batch before it reaches Parent
        let batchParent = NSEntityDescription.insertNewObject(forEntityName: "BatchParent", into: stack.context2)
        batchParent.setValue("batch", forKey: "name")
        stack.save(stack.context2)

        let ensemble1 = stack.ensemble1
        nonisolated(unsafe) var saves = 0
        stack.shouldSaveBlock = { ensemble, _, reparationContext in
            guard ensemble === ensemble1 else { return }
            saves += 1
            guard saves == 1 else { return }
            reparationContext.performAndWait {
                NSEntityDescription.insertNewObject(forEntityName: "Parent", into: reparationContext).setValue("inserted", forKey: "name")
            }
        }
        // The app's context takes hold of every parent it is told about
        nonisolated(unsafe) var held: [NSManagedObject] = []
        let context1 = stack.context1
        stack.didMergeBlock = { ensemble in
            guard ensemble === ensemble1 else { return }
            context1.performAndWait {
                held += (try? context1.fetch(NSFetchRequest<NSManagedObject>(entityName: "Parent"))) ?? []
            }
        }
        stack.ensemble1.eventStore.needsFullIntegration = true
        try await stack.syncEnsemble(stack.ensemble2)
        try await stack.syncEnsemble(stack.ensemble1)
        stack.shouldSaveBlock = nil
        stack.didMergeBlock = nil

        // The premise: the delegate ran twice or more (a batch save came first), and its object,
        // which the app's context held, is now a pending deletion there
        #expect(saves >= 2)
        #expect(held.count >= 2)
        #expect(stack.context1.deletedObjects.count == 1)
        #expect(names(stack.context1) == ["home"])

        let before = try ownSaves(stack.ensemble1)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1) == ["home"])
        #expect(names(stack.context2) == ["home"])
    }

    // MARK: - Deletions the app makes are still recorded

    @Test("A deletion the app makes is recorded and reaches the other device")
    func localDeletionIsRecorded() async throws {
        try await shareParents(named: ["work"])
        let before = try ownSaves(stack.ensemble1)

        try delete("work", in: stack.context1)
        stack.save(stack.context1)
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1).isEmpty)
        #expect(names(stack.context2).isEmpty)
    }

    @Test("Both devices delete the same object before they sync")
    func deletedOnBothDevices() async throws {
        try await shareParents(named: ["work"])
        let before = try ownSaves(stack.ensemble1)

        try delete("work", in: stack.context2)
        stack.save(stack.context2)
        try delete("work", in: stack.context1)
        stack.save(stack.context1)
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1).isEmpty)
        #expect(names(stack.context2).isEmpty)
    }

    @Test("An object made again on the receiving device, then deleted there, is deleted everywhere", arguments: [false, true])
    func madeAgainLocallyThenDeleted(savesAfterTheMerge: Bool) async throws {
        try await shareParents(named: ["work"])
        let held = stack.fetchParents(in: stack.context1)
        try await deleteOnDevice2AndMergeOnDevice1("work")
        if savesAfterTheMerge { stack.save(stack.context1) }

        // Device 1 makes the object again itself
        stack.insertParent(name: "work", in: stack.context1)
        stack.save(stack.context1)
        try await syncAll()
        #expect(names(stack.context1) == ["work"])
        #expect(names(stack.context2) == ["work"])

        // And then really deletes it
        let before = try ownSaves(stack.ensemble1)
        try delete("work", in: stack.context1)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1).isEmpty)
        #expect(names(stack.context2).isEmpty)
    }

    @Test("An object made again on the other device, then deleted here, is deleted everywhere", arguments: [false, true])
    func madeAgainRemotelyThenDeleted(savesAfterTheMerge: Bool) async throws {
        try await shareParents(named: ["work"])
        let held = stack.fetchParents(in: stack.context1)
        try await deleteOnDevice2AndMergeOnDevice1("work")
        if savesAfterTheMerge { stack.save(stack.context1) }

        // Device 2 makes the object again, and device 1 receives it
        stack.insertParent(name: "work", in: stack.context2)
        stack.save(stack.context2)
        try await syncAll()
        #expect(names(stack.context1) == ["work"])
        #expect(names(stack.context2) == ["work"])

        // Device 1 really deletes the object it received
        let before = try ownSaves(stack.ensemble1)
        try delete("work", in: stack.context1)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1).isEmpty)
        #expect(names(stack.context2).isEmpty)
    }

    @Test("One save with a merged deletion and a deletion the app made records only the app's")
    func mergedAndLocalDeletionInOneSave() async throws {
        try await shareParents(named: ["home", "work"])
        let held = stack.fetchParents(in: stack.context1)
        try await deleteOnDevice2AndMergeOnDevice1("work")
        let before = try ownSaves(stack.ensemble1)

        // The app deletes another object, and saves both deletions at once
        try delete("home", in: stack.context1)
        #expect(stack.context1.deletedObjects.count == 2)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        // Device 2 makes "work" again before it has synced again
        stack.insertParent(name: "work", in: stack.context2)
        stack.save(stack.context2)
        try await syncAll()
        #expect(names(stack.context1) == ["work"])
        #expect(names(stack.context2) == ["work"])
    }

    @Test("The app closes after the merge and opens again: an object made again stays, and its real deletion is recorded")
    func relaunchAfterTheMerge() async throws {
        try await shareParents(named: ["work"])
        let held = stack.fetchParents(in: stack.context1)
        try await deleteOnDevice2AndMergeOnDevice1("work")
        #expect(stack.context1.deletedObjects.count == 1)
        #expect(try storeURI(ofParent: "work", in: stack.ensemble1) == nil)
        withExtendedLifetime(held) {}

        // The app closes with the merged deletion unsaved, and opens again. The cleared
        // store URI is what the new launch finds in the event store.
        stack.context1.reset()
        try #require(stack.reopenEnsemble1())

        // Device 2 makes the object again, and device 1 receives it
        stack.insertParent(name: "work", in: stack.context2)
        stack.save(stack.context2)
        try await syncAll()
        #expect(names(stack.context1) == ["work"])
        #expect(names(stack.context2) == ["work"])
        #expect(try storeURI(ofParent: "work", in: stack.ensemble1) != nil)

        // An edit on device 1 reaches device 2: the object is a full member of the sync again
        try #require(stack.fetchParent(named: "work", in: stack.context1)).setValue(Date(timeIntervalSinceReferenceDate: 99), forKey: "date")
        stack.save(stack.context1)
        try await syncAll()
        #expect(stack.fetchParent(named: "work", in: stack.context2)?.value(forKey: "date") as? Date == Date(timeIntervalSinceReferenceDate: 99))

        // Device 1 really deletes it
        let before = try ownSaves(stack.ensemble1)
        try delete("work", in: stack.context1)
        stack.save(stack.context1)
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)
        try await syncAll()
        #expect(names(stack.context1).isEmpty)
        #expect(names(stack.context2).isEmpty)
    }

    // MARK: - Deletions the merge makes itself

    /// The delegate deletes an object in the reparation context. That deletion is recorded only
    /// in the merge event. An app that saves in reaction to the merge makes the merge start
    /// again, and the first merge event is deleted with the delegate's deletion in it; the
    /// second attempt finds nothing to repair. The app's save of the pending deletion is then
    /// the only record of it, and must not be left out.
    @Test("A deletion the delegate makes in the merge reaches the other device", arguments: [false, true])
    func reparationDeletion(appSavesDuringTheMerge: Bool) async throws {
        try await shareParents(named: ["dup", "home", "work"])
        let held = stack.fetchParents(in: stack.context1)

        let ensemble1 = stack.ensemble1
        nonisolated(unsafe) var repaired = false
        stack.shouldSaveBlock = { ensemble, _, reparationContext in
            guard ensemble === ensemble1, !repaired else { return }
            repaired = true
            reparationContext.performAndWait {
                let fetch = NSFetchRequest<NSManagedObject>(entityName: "Parent")
                fetch.predicate = NSPredicate(format: "name == %@", "dup")
                for object in (try? reparationContext.fetch(fetch)) ?? [] { reparationContext.delete(object) }
            }
        }
        nonisolated(unsafe) var savesDuringTheMerge = 0
        let context1 = stack.context1
        stack.didMergeBlock = { ensemble in
            guard appSavesDuringTheMerge, ensemble === ensemble1 else { return }
            context1.performAndWait {
                if context1.hasChanges { try! context1.save(); savesDuringTheMerge += 1 }
            }
        }

        // Device 2's deletion of "work" gives device 1 a merge, in which its delegate deletes "dup"
        try await deleteOnDevice2AndMergeOnDevice1("work")
        #expect(repaired)
        #expect(savesDuringTheMerge == (appSavesDuringTheMerge ? 1 : 0))
        stack.didMergeBlock = nil
        stack.shouldSaveBlock = nil

        // A later save of the app, with what is still pending, records no deletion again
        let before = try ownSaves(stack.ensemble1)
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions)

        try await syncAll()
        #expect(names(stack.context1) == ["home"])
        #expect(names(stack.context2) == ["home"])
    }

    /// The delegate deletes a parent whose `children` relationship cascades. The cascade
    /// happens when the merge is saved, after the reparation changes were recorded, so the
    /// child's deletion is in no event of the merge. The app's save of the pending child
    /// deletion is its only record, and must not be left out.
    @Test("A cascade from a deletion the delegate makes reaches the other device")
    func reparationCascade() async throws {
        stack.globalIdentifiersBlock = { @Sendable objects in objects.map { $0.value(forKey: "name") as? String ?? "" } }
        try await stack.attachStores()
        let dup = stack.insertParent(name: "dup", in: stack.context1)
        stack.insertChild(name: "kid", in: stack.context1).setValue(dup, forKey: "parentWithSiblings")
        stack.insertParent(name: "home", in: stack.context1)
        stack.insertParent(name: "work", in: stack.context1)
        stack.save(stack.context1)
        try await syncAll()
        #expect(stack.fetchChildren(in: stack.context2).count == 1)

        let held = stack.fetchParents(in: stack.context1) + stack.fetchChildren(in: stack.context1)
        for object in held { _ = object.value(forKey: "name") }

        let ensemble1 = stack.ensemble1
        nonisolated(unsafe) var repaired = false
        stack.shouldSaveBlock = { ensemble, _, reparationContext in
            guard ensemble === ensemble1, !repaired else { return }
            repaired = true
            reparationContext.performAndWait {
                let fetch = NSFetchRequest<NSManagedObject>(entityName: "Parent")
                fetch.predicate = NSPredicate(format: "name == %@", "dup")
                for object in (try? reparationContext.fetch(fetch)) ?? [] { reparationContext.delete(object) }
            }
        }

        try await deleteOnDevice2AndMergeOnDevice1("work")
        #expect(repaired)
        stack.shouldSaveBlock = nil

        // The premise: the cascaded child deletion is pending in the app's context
        #expect(stack.context1.deletedObjects.contains { $0.entity.name == "Child" })
        stack.save(stack.context1)
        withExtendedLifetime(held) {}

        try await syncAll()
        for context in [stack.context1, stack.context2] {
            #expect(names(context) == ["home"])
            #expect(stack.fetchChildren(in: context).isEmpty)
        }
    }

    // MARK: - A second context of the app

    @Test("A deletion saved by a background context is recorded once, and an object made again stays")
    func deletionMergedFromAnotherAppContext() async throws {
        try await shareParents(named: ["work"])
        let held = stack.fetchParents(in: stack.context1)
        let before = try ownSaves(stack.ensemble1)

        // A background context of the app on device 1 deletes the object and saves
        let background = NSManagedObjectContext(.privateQueue)
        background.persistentStoreCoordinator = stack.context1.persistentStoreCoordinator
        nonisolated(unsafe) var saveNotification: Notification?
        let token = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: background, queue: nil) { saveNotification = $0 }
        background.performAndWait {
            for object in try! background.fetch(NSFetchRequest<NSManagedObject>(entityName: "Parent")) { background.delete(object) }
            try! background.save()
        }
        NotificationCenter.default.removeObserver(token)
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        // The main context holds the object and merges that save: a pending deletion
        stack.context1.mergeChanges(fromContextDidSave: try #require(saveNotification))
        #expect(stack.context1.deletedObjects.count == 1)

        // Device 2 receives the deletion, and makes the object again
        try await syncAll()
        #expect(names(stack.context2).isEmpty)
        stack.insertParent(name: "work", in: stack.context2)
        stack.save(stack.context2)

        // The main context saves its pending deletion before device 1 has the new object
        stack.save(stack.context1)
        withExtendedLifetime(held) {}
        #expect(try ownSaves(stack.ensemble1).deletions == before.deletions + 1)

        try await syncAll()
        #expect(names(stack.context1) == ["work"])
        #expect(names(stack.context2) == ["work"])
    }

    // MARK: - Related objects

    @Test("A child of the deleted parent is given to the parent made again")
    func survivingChild() async throws {
        stack.globalIdentifiersBlock = { @Sendable objects in objects.map { $0.value(forKey: "name") as? String ?? "" } }
        try await stack.attachStores()
        let parent = stack.insertParent(name: "work", in: stack.context1)
        stack.insertChild(name: "kid", in: stack.context1).setValue(parent, forKey: "parent")
        stack.save(stack.context1)
        try await syncAll()

        // Device 1 holds both objects, with the relationship read in both directions
        let held = stack.fetchParents(in: stack.context1) + stack.fetchChildren(in: stack.context1)
        _ = stack.fetchParent(named: "work", in: stack.context1)?.value(forKey: "child")
        _ = stack.fetchChild(named: "kid", in: stack.context1)?.value(forKey: "parent")

        try await deleteOnDevice2AndMergeOnDevice1("work")
        stack.save(stack.context1)

        // Device 2 makes the parent again and gives it the child
        let madeAgain = stack.insertParent(name: "work", in: stack.context2)
        try #require(stack.fetchChild(named: "kid", in: stack.context2)).setValue(madeAgain, forKey: "parent")
        stack.save(stack.context2)
        try await syncAll()
        withExtendedLifetime(held) {}

        for context in [stack.context1, stack.context2] {
            #expect(names(context) == ["work"])
            let kid = try #require(stack.fetchChild(named: "kid", in: context))
            #expect((kid.value(forKey: "parent") as? NSManagedObject)?.value(forKey: "name") as? String == "work")
        }
    }

    // MARK: - The event store's record of where the object is

    /// Ensembles 2 once cleared an object's store URI when the integrator deleted the object,
    /// before the save. A merge that then failed or was cancelled left no URI, and the next
    /// merge could not find the object to delete (Ensembles 2 commit 77b94b1). The URI may
    /// only be cleared once the deletion is committed.
    @Test("A cancelled merge keeps the store URI, and the next merge still deletes the object")
    func cancelledMergeKeepsTheDeletion() async throws {
        try await shareParents(named: ["work"])
        #expect(try storeURI(ofParent: "work", in: stack.ensemble1) != nil)

        try delete("work", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsemble(stack.ensemble2)

        stack.shouldFailMerge = true
        await #expect(throws: (any Error).self) { try await stack.syncEnsemble(stack.ensemble1) }
        #expect(names(stack.context1) == ["work"])
        #expect(try storeURI(ofParent: "work", in: stack.ensemble1) != nil)

        stack.shouldFailMerge = false
        try await stack.syncEnsemble(stack.ensemble1)
        #expect(names(stack.context1).isEmpty)
        #expect(try storeURI(ofParent: "work", in: stack.ensemble1) == nil)
    }
}
}
