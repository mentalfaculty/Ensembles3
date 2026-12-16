import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// An event of a device reaches another device before an earlier event of the same device
/// (an upload that failed for one file and worked for the next ones, for example).
@Suite("HoleInStoreHistory", .serialized)
@MainActor
struct HoleInStoreHistoryTests {
    let stack = SyncTestStack()

    private var eventsDirectory: URL {
        URL(fileURLWithPath: stack.cloudRootDir).appendingPathComponent("com.ensembles.synctest/events")
    }

    private func eventFiles() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: eventsDirectory.path))
    }

    private func names(_ context: NSManagedObjectContext) -> [String] {
        context.reset()
        return stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    /// Device 1 saves "a", "b" and "c" in three saves and uploads them. Returns the event
    /// file of "a", moved out of the cloud folder, and where it belongs.
    private func uploadThreeSavesAndHideTheFirst() async throws -> (hidden: URL, home: URL) {
        try await stack.attachStores()
        try await stack.syncChanges()
        let before = try eventFiles()
        for name in ["a", "b", "c"] {
            stack.insertParent(name: name, in: stack.context1)
            stack.save(stack.context1)
        }
        try await stack.syncEnsemble(stack.ensemble1)
        let new = try eventFiles().subtracting(before).sorted { lhs, rhs in
            // <globalCount>_<store>_<revision>.cdeevent
            func revision(_ name: String) -> Int { Int(name.split(separator: ".")[0].split(separator: "_").last!)! }
            return revision(lhs) < revision(rhs)
        }
        let home = eventsDirectory.appendingPathComponent(new[0])
        let hidden = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent(new[0])
        try FileManager.default.moveItem(at: home, to: hidden)
        return (hidden, home)
    }

    /// Control: with no rebase in between, the earlier event is only late.
    @Test("Later events arrive first, then the earlier one: all three objects arrive")
    func laterEventsFirst() async throws {
        let (hidden, home) = try await uploadThreeSavesAndHideTheFirst()

        try await stack.syncEnsemble(stack.ensemble2)
        // "b" and "c" wait: device 2's own merge event knows device 1 only up to its baseline.
        #expect(names(stack.context2) == [])

        try FileManager.default.moveItem(at: hidden, to: home)
        try await stack.syncChanges()
        #expect(names(stack.context2) == ["a", "b", "c"])
        #expect(names(stack.context1) == ["a", "b", "c"])
    }

    /// The first rebase folds device 2's own event, the only one that names device 1's
    /// revision before the hole. After that nothing shows the hole, and the next rebase
    /// folds "b" and "c" into the baseline without "a". When "a" arrives it lies below the
    /// baseline and is dropped, and device 1 takes the newer baseline and deletes its "a".
    @Test("Later events arrive first, the device rebases, then the earlier one arrives: no object is lost")
    func laterEventsFirstThenRebase() async throws {
        let (hidden, home) = try await uploadThreeSavesAndHideTheFirst()

        try await stack.syncEnsemble(stack.ensemble2)
        for _ in 0..<3 { try await stack.rebaseEnsemble(stack.ensemble2) }

        try FileManager.default.moveItem(at: hidden, to: home)
        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(names(stack.context1) == ["a", "b", "c"])
        #expect(names(stack.context2) == ["a", "b", "c"])
    }

    /// The held-back event changes an object that both devices have. Without the hole
    /// check the change was lost on both devices, also on the one that made it.
    @Test("The held-back event is an update: its value arrives on both devices after rebases")
    func heldBackUpdate() async throws {
        try await stack.attachStores()
        let parent = stack.insertParent(name: "p", in: stack.context1)
        stack.save(stack.context1)
        try await stack.syncChanges()
        let before = try eventFiles()
        parent.setValue(42.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        for name in ["b", "c"] {
            stack.insertParent(name: name, in: stack.context1)
            stack.save(stack.context1)
        }
        try await stack.syncEnsemble(stack.ensemble1)
        func revision(_ name: String) -> Int { Int(name.split(separator: ".")[0].split(separator: "_").last!)! }
        let new = try eventFiles().subtracting(before).sorted { revision($0) < revision($1) }
        let home = eventsDirectory.appendingPathComponent(new[0])
        let hidden = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent(new[0])
        try FileManager.default.moveItem(at: home, to: hidden)

        try await stack.syncEnsemble(stack.ensemble2)
        for _ in 0..<3 { try await stack.rebaseEnsemble(stack.ensemble2) }
        try FileManager.default.moveItem(at: hidden, to: home)
        try await stack.syncChanges()
        try await stack.syncChanges()

        func value(_ context: NSManagedObjectContext) -> Double? {
            context.reset()
            return stack.fetchParent(named: "p", in: context)?.value(forKey: "doubleProperty") as? Double
        }
        #expect(value(stack.context1) == 42)
        #expect(value(stack.context2) == 42)
        #expect(names(stack.context2) == ["b", "c", "p"])
    }

    // MARK: The file stays away

    /// The test never puts the file back. The device that made the event still has its
    /// data: at its next sync it uploads the missing file again, or its rebase puts the
    /// event in a baseline that the other device takes. Either way closes the hole.
    @Test("The file stays away and device 2 rebases: both devices have everything after the device that made the events syncs and rebases")
    func holeClosesWhenOriginSyncsAgain() async throws {
        _ = try await uploadThreeSavesAndHideTheFirst()

        try await stack.syncEnsemble(stack.ensemble2)
        for _ in 0..<3 { try await stack.rebaseEnsemble(stack.ensemble2) }
        #expect(names(stack.context1) == ["a", "b", "c"])

        try await stack.rebaseEnsemble(stack.ensemble1)
        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(names(stack.context1) == ["a", "b", "c"])
        #expect(names(stack.context2) == ["a", "b", "c"])
    }

    /// A change by device 2 itself, made while the hole is open, reaches device 1. Device 1
    /// uploads the missing file again at its sync, so device 2 ends with everything.
    @Test("While a hole is open the device's own changes still sync, and the device that made the events uploads the missing file again")
    func ownChangesSyncWhileHoleIsOpen() async throws {
        _ = try await uploadThreeSavesAndHideTheFirst()
        try await stack.syncEnsemble(stack.ensemble2)
        stack.insertParent(name: "from-2", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(names(stack.context1) == ["a", "b", "c", "from-2"])
        #expect(names(stack.context2) == ["a", "b", "c", "from-2"])
    }

    /// No rebase is forced here. Device 1 has made no event since its baseline when the
    /// events arrive, as a device that was just attached or has just rebased. Its first
    /// sync after launch counts more than 150 events and rebases by itself.
    @Test("A natural rebase: 160 later events arrive first on a quiet device, then the earlier one: no object is lost")
    func naturalRebaseAcrossHole() async throws {
        try await stack.attachStores()
        try await stack.syncEnsemble(stack.ensemble2)
        let before = try eventFiles()
        stack.insertParent(name: "first", in: stack.context2)
        stack.save(stack.context2)
        for i in 0..<160 {
            stack.insertParent(name: "later-\(i)", in: stack.context2)
            stack.save(stack.context2)
        }
        try await stack.syncEnsemble(stack.ensemble2)
        func revision(_ name: String) -> Int { Int(name.split(separator: ".")[0].split(separator: "_").last!)! }
        let new = try eventFiles().subtracting(before).sorted { revision($0) < revision($1) }
        #expect(new.count == 161)
        let home = eventsDirectory.appendingPathComponent(new[0])
        let hidden = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent(new[0])
        try FileManager.default.moveItem(at: home, to: hidden)

        // Device 1's first sync since launch: its one natural rebase check.
        try await stack.syncEnsemble(stack.ensemble1)

        try FileManager.default.moveItem(at: hidden, to: home)
        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(names(stack.context1).count == 161)
        #expect(names(stack.context2).count == 161)
    }
}
}

/// The same hole, seen by the check that both a merge and a rebase use.
@Suite("HoleBeforeFirstEvent")
struct HoleBeforeFirstEventTests {
    let setup: TestEventStoreSetup

    init() throws { setup = try TestEventStoreSetup() }

    private func integrableRevisions() throws -> [RevisionNumber] {
        let manager = RevisionManager(eventStore: setup.eventStore)
        manager.allowModelToBeNil = true
        return try manager.integrableEvents(from: try setup.eventStore.fetchNonBaselineEvents()).events.compactMap {
            try setup.eventStore.fetchEventRevision(eventId: $0.id)?.revisionNumber
        }.sorted()
    }

    /// The baseline knows store "other" up to revision 5.
    private func addBaseline() throws {
        let baseline = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [100], revisions: [10])
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "other", revisionNumber: 5, eventId: baseline[0].id, isEventRevision: false)
    }

    @Test("Control: events that follow the baseline's revision are integrable")
    func noHole() throws {
        try addBaseline()
        try setup.addEvents(type: .save, storeId: "other", globalCounts: [106, 107, 108], revisions: [6, 7, 8])
        #expect(try integrableRevisions() == [6, 7, 8])
    }

    @Test("An event of a third device that knows an event after the hole waits too; one that does not is integrable")
    func eventsOfOtherDevicesAroundAHole() throws {
        try addBaseline()
        try setup.addEvents(type: .save, storeId: "other", globalCounts: [108, 109], revisions: [8, 9])
        let baseline = try #require(try setup.eventStore.fetchBaselineEvent())
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "third", revisionNumber: 0, eventId: baseline.id, isEventRevision: false)
        let third = try setup.addEvents(type: .save, storeId: "third", globalCounts: [110, 111], revisions: [1, 2])
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "other", revisionNumber: 5, eventId: third[0].id, isEventRevision: false)
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "other", revisionNumber: 9, eventId: third[1].id, isEventRevision: false)

        let manager = RevisionManager(eventStore: setup.eventStore)
        manager.allowModelToBeNil = true
        let integrable = try manager.integrableEvents(from: try setup.eventStore.fetchNonBaselineEvents()).events.map { event -> String in
            let revision = try #require(try setup.eventStore.fetchEventRevision(eventId: event.id))
            return "\(revision.persistentStoreIdentifier)#\(revision.revisionNumber)"
        }.sorted()
        #expect(integrable == ["third#1"])
    }

    /// The dependency behind the hole is not in the input. The stores are checked in no
    /// fixed order, so the answer must not depend on which one comes first.
    @Test("An event whose dependency lies behind a hole waits, also when the dependency is not in the input, every time")
    func dependencyBehindHoleNotInInput() throws {
        try addBaseline()
        let baseline = try #require(try setup.eventStore.fetchBaselineEvent())
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "third", revisionNumber: 0, eventId: baseline.id, isEventRevision: false)
        try setup.addEvents(type: .save, storeId: "other", globalCounts: [108], revisions: [8])
        let third = try setup.addEvents(type: .save, storeId: "third", globalCounts: [110], revisions: [1])
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "other", revisionNumber: 8, eventId: third[0].id, isEventRevision: false)

        for _ in 0..<25 {
            let manager = RevisionManager(eventStore: setup.eventStore)
            manager.allowModelToBeNil = true
            #expect(try manager.integrableEvents(from: third).events.isEmpty)
        }
    }

    /// A chain of dependencies that are not in the input: e#1 needs x#6, x#6 needs z#6,
    /// z#6 needs w#7, and w#6 is missing. (From the review: the answer was [] in 59 of 60
    /// runs and e#1 in one, while the scan range was taken again in each pass.)
    @Test("A chain of dependencies outside the input that ends behind a hole: the event waits, every time")
    func dependencyChainBehindHole() throws {
        let baseline = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [100], revisions: [10])[0]
        for (store, revision) in [("e", 0), ("k", 0), ("x", 5), ("z", 5), ("w", 5)] {
            try setup.eventStore.insertRevision(persistentStoreIdentifier: store, revisionNumber: RevisionNumber(revision), eventId: baseline.id, isEventRevision: false)
        }
        func add(_ store: String, _ revision: Int, _ globalCount: Int, knows: [(String, Int)]) throws -> StoreModificationEvent {
            let event = try setup.addEvents(type: .save, storeId: store, globalCounts: [GlobalCount(globalCount)], revisions: [RevisionNumber(revision)])[0]
            for (other, otherRevision) in knows {
                try setup.eventStore.insertRevision(persistentStoreIdentifier: other, revisionNumber: RevisionNumber(otherRevision), eventId: event.id, isEventRevision: false)
            }
            return event
        }
        _ = try add("w", 7, 101, knows: [])
        _ = try add("z", 6, 102, knows: [("w", 7)])
        _ = try add("x", 6, 103, knows: [("z", 6)])
        let e = try add("e", 1, 104, knows: [("x", 6)])
        let k = try add("k", 1, 105, knows: [("w", 7), ("z", 6)])

        for _ in 0..<200 {
            let manager = RevisionManager(eventStore: setup.eventStore)
            manager.allowModelToBeNil = true
            #expect(try manager.integrableEvents(from: [e, k]).events.isEmpty)
        }
    }

    @Test("A baseline that covers the hole frees the events after it")
    func newBaselineCoversTheHole() throws {
        try addBaseline()
        try setup.addEvents(type: .save, storeId: "other", globalCounts: [108, 109, 110], revisions: [8, 9, 10])
        #expect(try integrableRevisions() == [])

        // A device that had revisions 6 to 8 rebased; this device took its baseline.
        let baseline = try #require(try setup.eventStore.fetchBaselineEvent())
        var revisions = try setup.eventStore.revisionSet(forEventId: baseline.id)
        revisions.removeRevision(forPersistentStoreIdentifier: "other")
        revisions.addRevision(Revision(persistentStoreIdentifier: "other", revisionNumber: 8))
        try setup.eventStore.setRevisionSet(revisions, forEventId: baseline.id, eventStoreIdentifier: setup.persistentStoreIdentifier)
        #expect(try integrableRevisions() == [9, 10])
    }

    @Test("Events after a hole are not integrable, also when no event names the revision before the hole")
    func holeThatNoEventNames() throws {
        try addBaseline()
        try setup.addEvents(type: .save, storeId: "other", globalCounts: [108, 109], revisions: [8, 9])
        #expect(try integrableRevisions() == [])

        // The missing two arrive.
        try setup.addEvents(type: .save, storeId: "other", globalCounts: [106, 107], revisions: [6, 7])
        #expect(try integrableRevisions() == [6, 7, 8, 9])
    }
}
