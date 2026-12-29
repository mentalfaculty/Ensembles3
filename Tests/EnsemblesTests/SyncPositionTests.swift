import Testing
import Foundation
import CoreData
import SQLite3
@_spi(Testing) import Ensembles
import EnsemblesLocalFile
import EnsemblesMemory

// MARK: - Values

@Suite("SyncPosition values")
struct SyncPositionValueTests {
    private let position = SyncPosition(revisions: ["A": 3, "B": 5])

    @Test("Reached: equal, or higher")
    func reached() {
        #expect(position.isReached(by: position))
        #expect(position.isReached(by: SyncPosition(revisions: ["A": 4, "B": 5])))
        #expect(position.isReached(by: SyncPosition(revisions: ["A": 3, "B": 9])))
    }

    @Test("Not reached: one store is lower, even when another is higher")
    func lower() {
        #expect(!position.isReached(by: SyncPosition(revisions: ["A": 2, "B": 5])))
        #expect(!position.isReached(by: SyncPosition(revisions: ["A": 9, "B": 4])))
    }

    @Test("A store missing from the other position: not reached. A store missing from this one: no matter")
    func missingStore() {
        #expect(!position.isReached(by: SyncPosition(revisions: ["A": 3])))
        #expect(!SyncPosition(revisions: ["A": 0]).isReached(by: SyncPosition(revisions: ["B": 5])))
        #expect(position.isReached(by: SyncPosition(revisions: ["A": 3, "B": 5, "C": 0])))
    }

    @Test("An empty position is reached by every position, and reaches no other")
    func empty() {
        let empty = SyncPosition(revisions: [:])
        #expect(empty.isReached(by: empty))
        #expect(empty.isReached(by: position))
        #expect(!position.isReached(by: empty))
    }

    /// Apps keep this for months: the form must not change. It has a key, so that a later
    /// version can add a field.
    @Test("The JSON form is an object with the revisions by store identifier")
    func encodedForm() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let big = SyncPosition(revisions: ["storeB": 9_007_199_254_740_993, "storeA": 0])
        let json = String(decoding: try encoder.encode(big), as: UTF8.self)
        #expect(json == #"{"revisions":{"storeA":0,"storeB":9007199254740993}}"#)
        #expect(try JSONDecoder().decode(SyncPosition.self, from: Data(json.utf8)) == big)
        #expect(try JSONDecoder().decode(SyncPosition.self, from: Data(#"{"later":1,"revisions":{"storeA":2}}"#.utf8)) == SyncPosition(revisions: ["storeA": 2]))
    }

    @Test("Any other form is refused", arguments: [#"{"storeA":0,"storeB":5}"#, "{}", "[]", #"{"revisions":null}"#, #"{"revisions":["storeA",1]}"#, #"{"revisions":{"storeA":"1"}}"#, #"{"revisions":{"storeA":1.5}}"#])
    func otherForms(json: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(SyncPosition.self, from: Data(json.utf8)) }
    }
}

// MARK: - Ensembles

/// A device with an empty store that looks at the cloud: a third ensemble, made from the
/// same pieces as the two of `SyncTestStack`.
private final class LookDevice: NSObject, CoreDataEnsembleDelegate, @unchecked Sendable {
    let context: NSManagedObjectContext
    let ensemble: CoreDataEnsemble
    var failsMerge = false

    init(stack: SyncTestStack, cloudDirectory: String? = nil, ensembleIdentifier: String? = nil) {
        let root = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent("look-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("store.sql")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: stack.model1)
        try! coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: nil)
        context = NSManagedObjectContext(.mainQueue)
        context.persistentStoreCoordinator = coordinator
        context.stalenessInterval = 0
        context.mergePolicy = NSMergePolicy.mergeByPropertyStoreTrump
        ensemble = CoreDataEnsemble(
            ensembleIdentifier: ensembleIdentifier ?? stack.ensembleIdentifier,
            persistentStoreURL: storeURL,
            persistentStoreOptions: nil,
            managedObjectModelURL: stack.testModelURL,
            managedObjectModel: stack.model1,
            cloudFileSystem: LocalCloudFileSystem(rootDirectory: cloudDirectory ?? stack.cloudRootDir),
            localDataRootDirectoryURL: root.appendingPathComponent("eventData")
        )!
        super.init()
        ensemble.delegate = self
    }

    deinit { ensemble.dismantle() }

    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, globalIdentifiersForManagedObjects objects: [NSManagedObject]) -> [String] {
        objects.map { ($0.value(forKey: "name") as? String) ?? $0.objectID.uriRepresentation().absoluteString }
    }

    func coreDataEnsemble(_ ensemble: CoreDataEnsemble, shouldSaveMergedChangesIn savingContext: NSManagedObjectContext, reparationContext: NSManagedObjectContext) -> Bool {
        !failsMerge
    }

    func look() async throws {
        if !ensemble.isAttached { try await ensemble.attachPersistentStore() }
        try await ensemble.sync(options: .suppressRebase)
    }
}

/// Filled by one thread while another waits on `done`.
private final class ReadResult: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    var error: (any Error)?
    var position: SyncPosition?
    var revisionDuringSave: Int64 = -1
    var finishedDuringSave = false
    var fired = false

    func waitUntilDone(seconds: Double) -> Bool { done.wait(timeout: .now() + seconds) == .success }
}

extension SyncTests {
@Suite("SyncPosition", .serialized)
@MainActor
struct SyncPositionTests {
    let stack = SyncTestStack()

    private var a: CoreDataEnsemble { stack.ensemble1 }
    private var b: CoreDataEnsemble { stack.ensemble2 }

    private func id(_ ensemble: CoreDataEnsemble) throws -> String {
        try #require(ensemble.eventStore.persistentStoreIdentifier)
    }

    private func names(_ context: NSManagedObjectContext) -> Set<String> {
        context.reset()
        return Set(stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String })
    }

    private func add(_ name: String, to context: NSManagedObjectContext) {
        stack.insertParent(name: name, in: context)
        stack.save(context)
    }

    private func delete(_ name: String, from context: NSManagedObjectContext) throws {
        context.delete(try #require(stack.fetchParent(named: name, in: context)))
        stack.save(context)
    }

    /// Three rounds in which both devices add an object. Ends with both devices equal.
    private func syncSeveralRounds() async throws {
        add("a0", to: stack.context1)
        try await stack.attachStores()
        for round in 1...3 {
            add("a\(round)", to: stack.context1)
            add("b\(round)", to: stack.context2)
            try await stack.syncChangesAndSuppressRebase()
        }
        #expect(names(stack.context1) == ["a0", "a1", "a2", "a3", "b1", "b2", "b3"])
    }

    private func expectRefused(_ ensemble: CoreDataEnsemble, _ line: SourceLocation = #_sourceLocation) async {
        for includingOwnSaves in [true, false] {
            await #expect(throws: EnsembleError.disallowedStateChange, sourceLocation: line) {
                _ = try await ensemble.syncPosition(includingOwnSaves: includingOwnSaves)
            }
        }
    }

    /// The event files of a store in the cloud, by revision.
    private func eventFiles(of storeID: String) -> [(revision: Int, path: String)] {
        stack.contentsOfDirectory(atPath: stack.cloudEventsDir())
            .filter { $0.contains("_\(storeID)_") }
            .map { (Int($0.split(separator: ".")[0].split(separator: "_")[2])!, stack.cloudEventsDir() + "/" + $0) }
            .sorted { $0.0 < $1.0 }
    }

    // MARK: The states of one store

    @Test("Not attached: refused")
    func notAttached() async throws {
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await a.syncPosition() }
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await a.hasMerged(SyncPosition(revisions: [:])) }
    }

    @Test("After an attach, before the first sync: the own store at revision 0, nothing of the cloud")
    func afterAttach() async throws {
        add("a", to: stack.context1)
        try await a.attachPersistentStore()
        try await a.sync()
        let positionOfA = try await a.syncPosition()

        try await b.attachPersistentStore()
        #expect(try await b.syncPosition() == SyncPosition(revisions: [id(b): 0]))
        #expect(try await b.syncPosition(includingOwnSaves: false) == SyncPosition(revisions: [id(b): 0]))
        #expect(try await b.hasMerged(positionOfA) == false)
        #expect(try await b.hasMerged(b.syncPosition()))
    }

    @Test("After a first sync that merged a baseline, and after a sync with nothing to merge")
    func afterBaselineAndIdleSync() async throws {
        add("a", to: stack.context1)
        try await a.attachPersistentStore()
        try await a.sync()
        let positionOfA = try await a.syncPosition()
        #expect(positionOfA == SyncPosition(revisions: [try id(a): 0]), "a sync with nothing to merge makes no event")

        try await b.attachPersistentStore()
        try await b.sync()
        #expect(names(stack.context2) == ["a"])
        let first = try await b.syncPosition()
        #expect(first == SyncPosition(revisions: [try id(a): 0, try id(b): 1]), "revision 1 is the merge event of B")
        #expect(try await b.hasMerged(positionOfA))

        try await b.sync()
        #expect(try await b.syncPosition() == first)
        #expect(try await b.hasMerged(positionOfA))
    }

    @Test("Downloaded but not merged: not in the position")
    func retrievedOnly() async throws {
        try await syncSeveralRounds()
        let before = try await b.syncPosition()
        add("late", to: stack.context1)
        try await stack.syncEnsembleAndSuppressRebase(a)
        let positionOfA = try await a.syncPosition()

        try await b.sync(options: .cloudFileRetrievalOnly)
        #expect(try await b.hasMerged(before))
        #expect(try await b.hasMerged(positionOfA) == false)
        // The events wait, as they do after a merge that stopped. The two look the same.
        await expectRefused(b)

        try await stack.syncEnsembleAndSuppressRebase(b)
        #expect(try await b.hasMerged(positionOfA))
        #expect(positionOfA.isReached(by: try await b.syncPosition()), "a completed merge is in the next position")
    }

    @Test("Own saves that are not synced: only with includingOwnSaves, and reached by a look after the sync")
    func ownSaves() async throws {
        try await syncSeveralRounds()
        let ownID = try id(a)
        let synced = try await a.syncPosition()
        let atMerge = try await a.syncPosition(includingOwnSaves: false)

        add("new1", to: stack.context1)
        add("new2", to: stack.context1)
        let withSaves = try await a.syncPosition()
        let syncedRevision = try #require(synced.revisions[ownID])
        #expect(withSaves.revisions[ownID] == syncedRevision + 2)
        #expect(try await a.syncPosition(includingOwnSaves: false) == atMerge)
        #expect(try await a.hasMerged(withSaves))

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(synced))
        #expect(try await look.ensemble.hasMerged(withSaves) == false)

        try await stack.syncEnsembleAndSuppressRebase(a)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(withSaves))
        #expect(names(look.context).isSuperset(of: ["new1", "new2"]))
    }

    @Test("After a rebase by this device, and after taking the rebased baseline of another")
    func afterRebase() async throws {
        try await syncSeveralRounds()
        let beforeA = try await a.syncPosition()
        let beforeB = try await b.syncPosition()

        try await stack.rebaseEnsemble(b)
        #expect(try await b.hasMerged(beforeA))
        #expect(try await b.hasMerged(beforeB))
        let rebased = try await b.syncPosition()

        try await stack.syncEnsembleAndSuppressRebase(a)
        #expect(try await a.hasMerged(beforeA))
        #expect(try await a.hasMerged(beforeB))

        // The rebase ended with a merge event of B that changes no objects. A does not merge
        // such an event alone, so it is not counted until B sends a change.
        #expect(try await a.hasMerged(rebased) == false)
        _ = try await a.syncPosition()
        add("own", to: stack.context1)
        _ = try await a.syncPosition()
        _ = try await a.syncPosition(includingOwnSaves: false)
        add("more", to: stack.context2)
        try await stack.syncEnsembleAndSuppressRebase(b)
        try await stack.syncEnsembleAndSuppressRebase(a)
        #expect(try await a.hasMerged(rebased))

        // A look merges everything at once, so it counts that event too.
        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(rebased))
    }

    // MARK: A look at the cloud

    @Test("A look at the whole cloud has merged the position, and has every object")
    func wholeCloud() async throws {
        try await syncSeveralRounds()
        let objects = names(stack.context1)
        let position = try await a.syncPosition()

        // Stored and read again, as an app does.
        let stored = try JSONDecoder().decode(SyncPosition.self, from: JSONEncoder().encode(position))
        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(stored))
        #expect(names(look.context).isSuperset(of: objects))
    }

    @Test("After deletions that a rebase folded: merged, and the deleted objects are absent")
    func foldedDeletions() async throws {
        try await syncSeveralRounds()
        let position = try await a.syncPosition()

        try delete("a1", from: stack.context2)
        try delete("b2", from: stack.context2)
        try await stack.rebaseEnsemble(b)
        try await stack.syncChangesAndSuppressRebase()
        for _ in 0..<3 { try await stack.rebaseEnsemble(b) }
        let deletions = try b.eventStore.fetchNonBaselineEvents().flatMap { try b.eventStore.fetchObjectChanges(eventId: $0.id) }.filter { $0.type == .delete }
        #expect(deletions.isEmpty, "the test needs the deletions folded")

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position))
        #expect(names(look.context) == ["a0", "a2", "a3", "b1", "b3"])
    }

    /// The hole in `includingOwnSaves: false`: the look lacks an object of A, and the
    /// position without own saves does not show it.
    @Test("The last event file of A is missing: only the position with own saves shows it")
    func lastFileMissing() async throws {
        try await syncSeveralRounds()
        add("last", to: stack.context1)
        try await stack.syncEnsembleAndSuppressRebase(a)
        let withSaves = try await a.syncPosition()
        let atMerge = try await a.syncPosition(includingOwnSaves: false)
        try FileManager.default.removeItem(atPath: try #require(eventFiles(of: id(a)).last).path)

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(!names(look.context).contains("last"))
        #expect(try await look.ensemble.hasMerged(withSaves) == false)
        #expect(try await look.ensemble.hasMerged(atMerge), "true, although the object is missing")
    }

    @Test("An event file in the middle is missing: not merged", arguments: [true, false])
    func middleFileMissing(ofA: Bool) async throws {
        try await syncSeveralRounds()
        let position = try await a.syncPosition()
        let files = eventFiles(of: try id(ofA ? a : b))
        try #require(files.count >= 3)
        try FileManager.default.removeItem(atPath: files[files.count / 2].path)

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position) == false)
        let own = try id(look.ensemble)
        let held = try await look.ensemble.syncPosition()
        let hole = files[files.count / 2].revision
        #expect(held.revisions[own] != nil)
        #expect((held.revisions[try id(ofA ? a : b)] ?? -1) < Int64(hole), "nothing from the hole on")
    }

    @Test("The cloud was wiped and filled again by B: not merged")
    func wipedCloud() async throws {
        try await syncSeveralRounds()
        let position = try await a.syncPosition()
        try await b.detachPersistentStore()
        try FileManager.default.removeItem(atPath: stack.cloudRootDir + "/" + stack.ensembleIdentifier)
        try await b.attachPersistentStore()
        try await b.sync()

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(names(look.context) == names(stack.context1), "the objects alone do not show it")
        #expect(try await look.ensemble.hasMerged(position) == false)
    }

    @Test("Another folder, or another ensemble identifier: not merged")
    func anotherCloud() async throws {
        try await syncSeveralRounds()
        let position = try await a.syncPosition()

        let otherName = LookDevice(stack: stack, ensembleIdentifier: "com.ensembles.other")
        try await otherName.look()
        #expect(try await otherName.ensemble.hasMerged(position) == false)

        let folder = stack.testRootDirectory + "/othercloud"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let otherFolder = LookDevice(stack: stack, cloudDirectory: folder)
        try await otherFolder.look()
        #expect(try await otherFolder.ensemble.hasMerged(position) == false)
    }

    // MARK: Baselines that are not merged

    @Test("A part of a multipart baseline is missing: not merged, and merged when it arrives")
    func baselinePartMissing() async throws {
        for i in 0..<60 { stack.insertObject(entity: "BatchParent", name: "batch\(i)", in: stack.context1) }
        stack.save(stack.context1)
        try await a.attachPersistentStore()
        try await a.sync()
        let position = try await a.syncPosition()
        let part = try #require(stack.contentsOfDirectory(atPath: stack.cloudBaselinesDir()).first { $0.contains("_2of") })
        let home = stack.cloudBaselinesDir() + "/" + part
        let hidden = stack.testRootDirectory + "/" + part
        try FileManager.default.moveItem(atPath: home, toPath: hidden)

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position) == false)

        try FileManager.default.moveItem(atPath: hidden, toPath: home)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position))
    }

    @Test("A baseline waits for a data file: not merged, and merged when the file arrives")
    func baselineDataFileMissing() async throws {
        let parent = stack.insertParent(name: "a", in: stack.context1)
        parent.setValue(Data(repeating: 7, count: 10_500), forKey: "data")
        stack.save(stack.context1)
        try await a.attachPersistentStore()
        try await a.sync()
        let position = try await a.syncPosition()
        let dataDirectory = stack.cloudRootDir + "/" + stack.ensembleIdentifier + "/data"
        let file = try #require(stack.contentsOfDirectory(atPath: dataDirectory).first)
        let hidden = stack.testRootDirectory + "/" + file
        try FileManager.default.moveItem(atPath: dataDirectory + "/" + file, toPath: hidden)

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(names(look.context).isEmpty)
        #expect(try await look.ensemble.hasMerged(position) == false)
        #expect(try await look.ensemble.syncPosition().revisions[id(a)] == nil)

        try FileManager.default.moveItem(atPath: hidden, toPath: dataDirectory + "/" + file)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position))
    }

    /// A sync takes a baseline before it merges it. When the merge then fails, the event
    /// store has a baseline that the persistent store does not hold.
    @Test("The merge of a new baseline failed: nothing is merged, and the position is refused")
    func mergeOfBaselineFailed() async throws {
        add("a", to: stack.context1)
        try await a.attachPersistentStore()
        try await a.sync()
        let position = try await a.syncPosition()

        let look = LookDevice(stack: stack)
        look.failsMerge = true
        await #expect(throws: (any Error).self) { try await look.look() }
        #expect(names(look.context).isEmpty)
        #expect(try await look.ensemble.hasMerged(position) == false)
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await look.ensemble.syncPosition() }
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await look.ensemble.syncPosition(includingOwnSaves: false) }

        look.failsMerge = false
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position))
    }

    /// A rebase folds downloaded events into the baseline before the merge of the same
    /// sync, and the baseline keeps its identifier.
    @Test("A rebase folded events of another store, and the merge failed: those events are not merged")
    func mergeAfterRebaseFailed() async throws {
        try await syncSeveralRounds()
        for i in 0..<3 {
            add("late\(i)", to: stack.context1)
            try await stack.syncEnsembleAndSuppressRebase(a)
        }
        let position = try await a.syncPosition()

        stack.shouldFailMerge = true
        // The first failed sync folds the events. The later ones fold the last merge event of
        // B as well, and then only the baseline is left to read.
        for _ in 0..<3 {
            await #expect(throws: (any Error).self) { try await stack.rebaseEnsemble(b) }
            #expect(try await b.hasMerged(position) == false)
            await expectRefused(b)
        }
        #expect(b.eventStore.lastMergeRevisionSaved == -1, "the test needs the merge event folded")
        #expect(!names(stack.context2).contains("late0"))

        stack.shouldFailMerge = false
        try await stack.syncEnsembleAndSuppressRebase(b)
        #expect(try await b.hasMerged(position))
        #expect(names(stack.context2).isSuperset(of: ["late0", "late1", "late2"]))
    }

    // MARK: A merge that saved and did not complete

    /// Six new objects of B wait in the cloud for A.
    private func prepareBatchedMerge(withDataFile: Bool = false) async throws -> (before: SyncPosition, ofB: SyncPosition) {
        try await syncSeveralRounds()
        let before = try await a.syncPosition()
        for i in 0..<6 {
            let parent = stack.insertParent(name: "batch\(i)", in: stack.context2)
            if withDataFile && i == 0 { parent.setValue(Data(repeating: 7, count: 10_500), forKey: "data") }
        }
        stack.save(stack.context2)
        try await stack.syncEnsembleAndSuppressRebase(b)
        return (before, try await b.syncPosition())
    }

    /// A merge by A that stops after its first batch save. Call after `prepareBatchedMerge`.
    private func stopMergeAfterBatchSave() async throws {
        a.mergeBatchSizes = ["Parent": 2]
        let stack = self.stack
        stack.didMergeBlock = { _ in stack.shouldFailMerge = true }
        await #expect(throws: (any Error).self) { try await stack.syncEnsembleAndSuppressRebase(a) }
        stack.didMergeBlock = nil
        stack.shouldFailMerge = false

        let held = names(stack.context1).filter { $0.hasPrefix("batch") }.count
        #expect(held > 0 && held < 6, "the test needs a merge that saved a part: \(held)")
        #expect(a.eventStore.lastMergeRevisionSaved >= 0, "the test needs an older merge event to read")
    }

    /// The store holds objects of B that the last complete merge event does not name. The old
    /// position would let a store without those objects pass.
    @Test("A merge stopped after a batch save: the position is refused, also after a relaunch, until a merge completes", arguments: [false, true])
    func stoppedAfterBatchSave(relaunch: Bool) async throws {
        let (before, ofB) = try await prepareBatchedMerge()
        try await stopMergeAfterBatchSave()

        if relaunch {
            // What a kill leaves: the unfinished merge event. The launch removes it.
            let builder = EventBuilder(eventStore: a.eventStore)
            builder.makeNewEvent(ofType: .merge)
            _ = try #require(stack.reopenEnsemble1())
        }
        await expectRefused(a)
        #expect(try await a.hasMerged(before))
        #expect(try await a.hasMerged(ofB) == false)
        if relaunch { #expect(try a.eventStore.fetchEvents(types: [.incomplete], persistentStoreIdentifier: nil).isEmpty) }

        try await stack.syncEnsembleAndSuppressRebase(a)
        #expect(ofB.isReached(by: try await a.syncPosition()))
    }

    /// The save makes the merge start again (207), and the cancel stops the second try. A
    /// second try that is not stopped finds nothing to save, and completes.
    @Test("A save and a cancel from the merge handler: everything is in the store, and the position is refused")
    func abandonedByAppSave() async throws {
        let (_, ofB) = try await prepareBatchedMerge()
        let stack = self.stack
        stack.didMergeBlock = { ensemble in
            guard ensemble === stack.ensemble1 else { return }
            stack.context1.performAndWait { _ = stack.insertParent(name: UUID().uuidString, in: stack.context1) }
            stack.save(stack.context1)
            ensemble.cancelSync()
        }
        await #expect(throws: EnsembleError.cancelled) { try await stack.syncEnsembleAndSuppressRebase(a) }
        stack.didMergeBlock = nil
        #expect(names(stack.context1).isSuperset(of: (0..<6).map { "batch\($0)" }))
        await expectRefused(a)
        #expect(try await a.hasMerged(ofB) == false)

        try await stack.syncEnsembleAndSuppressRebase(a)
        #expect(ofB.isReached(by: try await a.syncPosition()))
    }

    /// A sync sets this mark when it joins baselines, before the merge. No event has to wait
    /// then: the changes are in the baseline, and the older merge event is still there.
    @Test("A full integration is due: the position is refused until it is done")
    func fullIntegrationIsDue() async throws {
        try await syncSeveralRounds()
        let before = try await a.syncPosition()
        a.eventStore.needsFullIntegration = true
        await expectRefused(a)
        #expect(try await a.hasMerged(before))

        try await stack.syncEnsembleAndSuppressRebase(a)
        #expect(before.isReached(by: try await a.syncPosition()))
    }

    /// The refusal must not hit an app whose syncs work.
    @Test("After every sync that worked the position can be read, also after a save, and it is reached by a look")
    func readableAfterEverySync() async throws {
        try await syncSeveralRounds()
        for round in 0..<12 {
            let onA = round % 3 != 0
            let (ensemble, context) = onA ? (a, stack.context1) : (b, stack.context2)
            add("r\(round)", to: context)
            if round % 4 == 1 { try delete("r\(round)", from: context) }
            try await ensemble.sync(options: round % 5 == 4 ? .forceRebase : .suppressRebase)
            let position = try await ensemble.syncPosition()
            _ = try await ensemble.syncPosition(includingOwnSaves: false)
            if round % 4 == 3 {
                let look = LookDevice(stack: stack)
                try await look.look()
                #expect(try await look.ensemble.hasMerged(position), "round \(round)")
            }
            add("s\(round)", to: context)
            _ = try await ensemble.syncPosition()
        }
    }

    // MARK: Own saves that are not recorded yet

    @Test("A save is not recorded yet: the position is refused, and can be read when it is")
    func captureRegistered() async throws {
        try await syncSeveralRounds()
        a.eventStore.registerIncompleteMandatoryEventIdentifier("token")
        await expectRefused(a)
        a.eventStore.deregisterIncompleteMandatoryEventIdentifier("token")
        _ = try await a.syncPosition()
    }

    /// The first statement of the call is the start of its own transaction, so the save begins
    /// after the first check for one.
    @Test("A save begins while the position is read: refused")
    func captureBeginsDuringRead() async throws {
        try await syncSeveralRounds()
        let store = a.eventStore
        let database = try #require(store.database)
        let result = ReadResult()
        database.afterStatementForTesting = {
            database.afterStatementForTesting = nil
            result.fired = true
            store.registerIncompleteMandatoryEventIdentifier("token")
        }
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await a.syncPosition() }
        database.afterStatementForTesting = nil
        #expect(result.fired)
        store.deregisterIncompleteMandatoryEventIdentifier("token")
        _ = try await a.syncPosition()
    }

    /// The launch detaches the store, but in a task of its own: a call of the app can come first.
    @Test("The app was killed while a save was recorded: the position is refused after the launch")
    func killedDuringCapture() async throws {
        try await syncSeveralRounds()
        a.eventStore.registerIncompleteMandatoryEventIdentifier("token")
        let reopened = try #require(stack.reopenEnsemble1())
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await reopened.syncPosition() }
    }

    /// Stops A as a kill does while it records a save, with `mark` in its metadata file.
    private func relaunchA(leavingMark mark: String) throws -> CoreDataEnsemble {
        a.dismantle()
        let file = stack.eventDataRoot1 + "/" + stack.ensembleIdentifier + "/store-metadata.plist"
        let metadata = try #require(NSMutableDictionary(contentsOfFile: file))
        metadata["incompleteMandatoryEventIdentifiers"] = [mark]
        try #require(metadata.write(toFile: file, atomically: true))
        return try #require(stack.reopenEnsemble1())
    }

    @Test("The app was killed after the event of a save was complete: the launch removes the mark, and the position has the save")
    func killedAfterCapture() async throws {
        try await syncSeveralRounds()
        let before = try await a.syncPosition()
        add("late", to: stack.context1)
        try await a.processPendingChanges()
        let expected = try await a.syncPosition()
        #expect(try expected.revisions[id(a)]! > before.revisions[id(a)]!)
        let saves = try a.eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: id(a))
        let mark = try #require(saves.max { $0.globalCount < $1.globalCount }).uniqueIdentifier

        let reopened = try relaunchA(leavingMark: mark)
        for _ in 0..<200 where !reopened.eventStore.incompleteMandatoryEventIdentifiers.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        #expect(try await reopened.syncPosition() == expected)
        #expect(reopened.isAttached)
        #expect(stack.detachErrors.isEmpty)
    }

    @Test("The app was killed before the event of a save was complete: refused after the launch, and after the detach")
    func killedWithHalfWrittenEvent() async throws {
        try await syncSeveralRounds()
        EventBuilder(eventStore: a.eventStore).makeNewEvent(ofType: .save, uniqueIdentifier: "half-written")
        try a.eventStore.flush()

        let reopened = try relaunchA(leavingMark: "half-written")
        await expectRefused(reopened)
        for _ in 0..<200 where reopened.isAttached { try await Task.sleep(nanoseconds: 25_000_000) }
        #expect(!reopened.isAttached)
        await expectRefused(reopened)
        #expect(stack.detachErrors.first as? EnsembleError == .dataCorruptionDetected)
    }

    /// Runs `block` once, on the saving thread, in the middle of the recording of a save.
    private func saveObject(_ name: String, during block: @escaping () -> Void) throws {
        let database = try #require(a.eventStore.database)
        stack.insertParent(name: name, in: stack.context1)
        var fired = false
        database.afterStatementForTesting = {
            database.afterStatementForTesting = nil
            fired = true
            block()
        }
        stack.save(stack.context1)
        database.afterStatementForTesting = nil
        try #require(fired, "the save wrote nothing to the event store")
    }

    @Test("A read in the middle of a real save is refused")
    func readDuringCapture() async throws {
        try await syncSeveralRounds()
        let ensemble = a
        let result = ReadResult()
        try saveObject("new") {
            result.revisionDuringSave = ensemble.eventStore.lastRevisionSaved
            Task.detached {
                do { _ = try await ensemble.syncPosition() } catch { result.error = error }
                result.done.signal()
            }
            // Bounded: a call that waits for the save must not hang the test.
            result.finishedDuringSave = result.waitUntilDone(seconds: 5)
        }
        #expect(result.finishedDuringSave)
        #expect(result.error as? EnsembleError == .disallowedStateChange)
        let own = try #require(try await a.syncPosition().revisions[id(a)])
        #expect(own == result.revisionDuringSave + 1, "the save was not complete at the read, and is now")
    }

    /// Below the check for a registered save: the reads wait for the transaction of a save.
    /// With the right code this cannot fail by timing. The reader gets the lock only after the
    /// save, however late it starts.
    @Test("The reads of a position see a save whole or not at all")
    func readsInOneTransaction() async throws {
        try await syncSeveralRounds()
        let store = a.eventStore
        let own = try id(a)
        let result = ReadResult()
        try saveObject("new") {
            result.revisionDuringSave = store.lastRevisionSaved
            Thread.detachNewThread {
                result.position = try? RevisionManager(eventStore: store).syncPosition(includingOwnSaves: true, persistentStoreHoldsBaseline: true)
                result.done.signal()
            }
            result.finishedDuringSave = result.waitUntilDone(seconds: 0.5)
        }
        if !result.finishedDuringSave { try #require(result.waitUntilDone(seconds: 10)) }
        #expect(!result.finishedDuringSave)
        #expect(result.position?.revisions[own] == result.revisionDuringSave + 1)
    }

    // MARK: Reads that fail

    @Test("The baseline has no revisions: an error, not an empty position")
    func revisionsMissing() async throws {
        add("a", to: stack.context1)
        try await a.attachPersistentStore()
        try a.eventStore.database?.execute("DELETE FROM revisions")
        await #expect(throws: EnsembleError.dataCorruptionDetected) { _ = try await a.syncPosition() }
        await #expect(throws: EnsembleError.dataCorruptionDetected) { _ = try await a.syncPosition(includingOwnSaves: false) }
    }

    /// The merge counts an event whose data files it cannot read as one that must wait.
    /// Events that wait do not refuse the position, so a failed read must not look like that.
    @Test("The check for waiting events cannot read: an error, not a position")
    func waitingEventsUnreadable() async throws {
        try await syncSeveralRounds()
        stack.insertParent(name: "late", in: stack.context1).setValue(Data(repeating: 7, count: 10_500), forKey: "data")
        stack.save(stack.context1)
        try await stack.syncEnsembleAndSuppressRebase(a)
        try await b.sync(options: .cloudFileRetrievalOnly)
        try b.eventStore.database?.execute("ALTER TABLE data_files RENAME TO data_files_away")
        await #expect(throws: SQLiteError.self) { _ = try await b.syncPosition() }
        try b.eventStore.database?.execute("ALTER TABLE data_files_away RENAME TO data_files")

        let folder = stack.eventDataRoot2 + "/" + stack.ensembleIdentifier + "/data"
        try FileManager.default.moveItem(atPath: folder, toPath: folder + "-away")
        await #expect(throws: CocoaError.self) { _ = try await b.syncPosition() }
        try FileManager.default.moveItem(atPath: folder + "-away", toPath: folder)
        await expectRefused(b)
    }

    /// The folders can be listed at the start of the check for waiting events, and not later. The
    /// events of the stopped merge must not look as if they wait for their data file then.
    @Test("The data folders go away during the check after a stopped merge: refused, not an old position")
    func dataFoldersGoDuringRead() async throws {
        _ = try await prepareBatchedMerge(withDataFile: true)
        try await stopMergeAfterBatchSave()
        #expect(!a.eventStore.allDataFilenames.isEmpty)
        await expectRefused(a)

        let root = stack.eventDataRoot1 + "/" + stack.ensembleIdentifier
        let folders = ["data", "newdata"].map { root + "/" + $0 }
        let database = try #require(a.eventStore.database)
        // The last merge revision is read for the position, and again after the folders are listed.
        nonisolated(unsafe) var mergeRevisionReads = 0
        nonisolated(unsafe) var moved = 0
        database.stepResultForTesting = { sql in
            guard moved == 0, sql.contains("SELECT MAX(r.revisionNumber)"), !sql.contains("OR e.type") else { return nil }
            mergeRevisionReads += 1
            // Two steps for the first read: its row, and the end of the rows.
            guard mergeRevisionReads == 3 else { return nil }
            for folder in folders where (try? FileManager.default.moveItem(atPath: folder, toPath: folder + "-away")) != nil { moved += 1 }
            return nil
        }
        await #expect(throws: (any Error).self) { _ = try await a.syncPosition() }
        database.stepResultForTesting = nil
        #expect(moved == 2)
        for folder in folders { try FileManager.default.moveItem(atPath: folder + "-away", toPath: folder) }
        await expectRefused(a)
    }

    /// Runs `read` with `code` in place of query step number `step` (from 1), counted over the
    /// queries whose SQL contains `text`. Returns the number of steps, and the SQL that got it.
    private func replacingStep(_ step: Int, with code: Int32, in text: String = "", of ensemble: CoreDataEnsemble, _ read: () async throws -> Void) async throws -> (steps: Int, replaced: String?) {
        let database = try #require(ensemble.eventStore.database)
        nonisolated(unsafe) var steps = 0
        nonisolated(unsafe) var replaced: String?
        database.stepResultForTesting = { sql in
            guard text.isEmpty || sql.contains(text) else { return nil }
            steps += 1
            guard steps == step else { return nil }
            replaced = sql
            return code
        }
        defer { database.stepResultForTesting = nil }
        try await read()
        return (steps, replaced)
    }

    /// The position names two stores. Without the error it would name only the first.
    @Test("The second revision of a position cannot be read: an error, not a shorter position", arguments: [true, false])
    func secondRevisionUnreadable(includingOwnSaves: Bool) async throws {
        try await syncSeveralRounds()
        #expect(try await a.syncPosition().revisions.count == 2)
        // Not through the ensemble: that reads the baseline's revisions first, with the same SQL.
        let manager = RevisionManager(eventStore: a.eventStore)
        let (steps, replaced) = try await replacingStep(2, with: SQLITE_IOERR, in: "FROM revisions WHERE eventId = ?", of: a) {
            #expect(throws: SQLiteError.self) { try manager.syncPosition(includingOwnSaves: includingOwnSaves, persistentStoreHoldsBaseline: true) }
        }
        #expect(steps == 2)
        #expect(replaced?.hasSuffix("FROM revisions WHERE eventId = ?") == true, "another query failed: \(replaced ?? "none")")
    }

    @Test("Any one step of the reads fails: an error, not a position", arguments: [false, true])
    func anyStepUnreadable(afterStoppedMerge: Bool) async throws {
        if afterStoppedMerge {
            _ = try await prepareBatchedMerge()
            try await stopMergeAfterBatchSave()
        } else {
            try await syncSeveralRounds()
        }
        var right: SyncPosition?
        let (steps, _) = try await replacingStep(.max, with: SQLITE_IOERR, of: a) { right = try? await a.syncPosition() }
        #expect((right == nil) == afterStoppedMerge)
        #expect(steps > 10)
        for step in 1...max(steps, 1) {
            var position: SyncPosition?
            var failure: (any Error)?
            let (_, replaced) = try await replacingStep(step, with: SQLITE_IOERR, of: a) {
                do { position = try await a.syncPosition() } catch { failure = error }
            }
            #expect(replaced != nil, "step \(step) was not reached")
            #expect(position == nil && failure is SQLiteError, "step \(step), \(String(describing: failure)): \(replaced ?? "")")
        }
        if afterStoppedMerge { await expectRefused(a) } else { _ = try await a.syncPosition() }
    }

    @Test("A query that always gives a row gives none: an error, not an older position")
    func lastRevisionGivesNoRow() async throws {
        try await syncSeveralRounds()
        // The last merge event is asked for first, the last own revision after it.
        let (_, last) = try await replacingStep(1, with: SQLITE_DONE, in: "SELECT MAX(r.revisionNumber)", of: a) {
            await #expect(throws: EnsembleError.dataCorruptionDetected) { _ = try await a.syncPosition(includingOwnSaves: false) }
        }
        #expect(last?.contains("e.type = ?") == true)
        let (_, own) = try await replacingStep(1, with: SQLITE_DONE, in: "OR e.type = ?)", of: a) {
            await #expect(throws: EnsembleError.dataCorruptionDetected) { _ = try await a.syncPosition() }
        }
        #expect(own != nil)
    }

    @Test("The last merge event is not there: an error, not the baseline's position")
    func mergeEventNotFound() async throws {
        try await syncSeveralRounds()
        #expect(a.eventStore.lastMergeRevisionSaved >= 0)
        let (_, replaced) = try await replacingStep(1, with: SQLITE_DONE, in: "WHERE r.persistentStoreIdentifier = ? AND r.revisionNumber = ?", of: a) {
            await #expect(throws: EnsembleError.dataCorruptionDetected) { _ = try await a.syncPosition() }
        }
        #expect(replaced != nil)
    }

    // MARK: Limits

    @Test("An empty position is never merged")
    func emptyPosition() async throws {
        try await syncSeveralRounds()
        #expect(try await a.hasMerged(SyncPosition(revisions: [:])) == false)
    }

    /// Also in the documentation: the save monitor works from the save notifications of contexts,
    /// and a batch insert posts none.
    @Test("An object made with a batch insert is not in the history")
    func batchInsert() async throws {
        try await syncSeveralRounds()
        let before = try await a.syncPosition()
        let request = NSBatchInsertRequest(entityName: "Parent", objects: [["name": "batch"]])
        try stack.context1.execute(request)
        #expect(names(stack.context1).contains("batch"))
        #expect(try await a.syncPosition() == before)

        try await stack.syncEnsembleAndSuppressRebase(a)
        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(a.syncPosition()))
        #expect(!names(look.context).contains("batch"))
    }

    /// What the documentation warns for: an object that never got into the history.
    @Test("An object left out by an attach with excludeLocalData: a look reaches the position without it")
    func excludedLocalData() async throws {
        add("local", to: stack.context1)
        try await a.attachPersistentStore(seedPolicy: .excludeLocalData)
        try await a.sync()
        #expect(names(stack.context1) == ["local"], "in an empty cloud nothing replaces it")
        let position = try await a.syncPosition()

        let look = LookDevice(stack: stack)
        try await look.look()
        #expect(try await look.ensemble.hasMerged(position))
        #expect(names(look.context).isEmpty)

        // The first baseline from another device removes it.
        add("b", to: stack.context2)
        try await b.attachPersistentStore()
        try await b.sync()
        try await a.sync()
        #expect(names(stack.context1) == ["b"])
    }

    // MARK: The container

    @Test("The Core Data container gives the answers of its ensemble")
    func container() async throws {
        let root = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent("container")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let container = try #require(CoreDataEnsembleContainer(
            name: "PositionTest",
            storeURL: root.appendingPathComponent("store.sqlite"),
            managedObjectModel: stack.model1,
            managedObjectModels: [stack.model1],
            cloudFileSystem: MemoryCloudFileSystem(),
            configuration: EnsembleContainerConfiguration(autoSyncPolicy: .manual, localDataRootDirectoryURL: root)
        ))
        defer { container.ensemble.dismantle() }
        container.globalIdentifiers = { objects in objects.map { $0.value(forKey: "name") as! String } }
        await #expect(throws: EnsembleError.disallowedStateChange) { _ = try await container.syncPosition() }
        #expect(await container.sync())
        add("a", to: container.viewContext)

        let own = try id(container.ensemble)
        let withSaves = try await container.syncPosition()
        #expect(withSaves == SyncPosition(revisions: [own: 1]))
        #expect(try await container.syncPosition(includingOwnSaves: false) == SyncPosition(revisions: [own: 0]))
        #expect(try await container.hasMerged(withSaves))
        #expect(try await container.hasMerged(SyncPosition(revisions: [own: 2])) == false)
    }

    // MARK: The queue

    @Test("Both calls wait for a sync that was asked for before them", arguments: [true, false])
    func waitsForSync(readsPosition: Bool) async throws {
        try await syncSeveralRounds()
        let position = try await a.syncPosition()
        let look = LookDevice(stack: stack)
        let ensemble = look.ensemble
        try await ensemble.attachPersistentStore()

        let sync = Task { try await ensemble.sync(options: .suppressRebase) }
        while ensemble.currentActivity != .syncing { await Task.yield() }
        if readsPosition {
            #expect(position.isReached(by: try await ensemble.syncPosition()))
        } else {
            #expect(try await ensemble.hasMerged(position))
        }
        #expect(ensemble.currentActivity == .none)
        try await sync.value
    }
}
}
