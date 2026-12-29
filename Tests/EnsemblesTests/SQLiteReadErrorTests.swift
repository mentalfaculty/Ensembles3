import Testing
import Foundation
import CoreData
import SQLite3
@_spi(Testing) import Ensembles

// A step of a query gives a row, the end of the rows, or an error. Before this fix every
// result that was not a row counted as the end of the rows, so a read that failed (a disk
// error, a locked file) looked like an event store that holds less. Callers that remove
// what the event store does not hold then removed live files or objects.

/// Fails chosen steps of an event store's queries with a disk read error.
private final class ReadFault: @unchecked Sendable {
    enum Kind: CaseIterable { case once, fromThenOn }

    private let database: SQLiteDatabase
    /// The number of steps since `count` or `fail`, also those that failed.
    var steps: Int { stepSQL.count }
    private(set) var stepSQL: [String] = []
    private(set) var failedSQL: [String] = []

    init(_ store: EventStore) throws {
        database = try #require(store.database)
    }

    func count() {
        fail(at: .max, .once)
    }

    /// Fails step number `position` (from 1) of the queries whose SQL contains `text`.
    func fail(at position: Int, _ kind: Kind, in text: String = "") {
        stepSQL = []
        failedSQL = []
        database.stepResultForTesting = { [unowned self] sql in
            guard text.isEmpty || sql.contains(text) else { return nil }
            stepSQL.append(sql)
            guard kind == .once ? steps == position : steps >= position else { return nil }
            failedSQL.append(sql)
            return SQLITE_IOERR
        }
    }

    func stop() {
        database.stepResultForTesting = nil
    }
}

private func isReadError(_ error: any Error) -> Bool {
    guard case SQLiteError.executionFailed(let code, _, _) = error else { return false }
    return code == SQLITE_IOERR
}

@Suite("SQLiteReadError")
struct SQLiteReadErrorTests {
    /// `abs` of the lowest integer is an error that SQLite itself gives, at the step of that row.
    private func database(failingRow: Int) throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: NSTemporaryDirectory() + "/readerror_\(UUID().uuidString).db")
        try db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, x INTEGER)")
        for id in 1...3 {
            try db.execute("INSERT INTO t (id, x) VALUES (?, ?)", bindings: [.integer(Int64(id)), .integer(id == failingRow ? .min : 5)])
        }
        return db
    }

    @Test("A query that fails at any row throws, and the next query is good", arguments: 1...3, ["", " WHERE id IN (1, 2, 3)"])
    func query(failingRow: Int, filter: String) throws {
        let db = try database(failingRow: failingRow)
        #expect(throws: SQLiteError.self) { try db.query("SELECT abs(x) FROM t\(filter) ORDER BY id") }
        try db.execute("UPDATE t SET x = 5")
        #expect(try db.query("SELECT abs(x) FROM t\(filter) ORDER BY id").count == 3)
    }

    @Test("A query for one row throws when the step fails, and gives nil only when there is no row")
    func singleRow() throws {
        let db = try database(failingRow: 1)
        #expect(throws: SQLiteError.self) { try db.querySingle("SELECT abs(x) FROM t WHERE id = ?", bindings: [.integer(1)]) }
        #expect(throws: SQLiteError.self) { try db.queryScalar("SELECT abs(x) FROM t WHERE id = ?", bindings: [.integer(1)]) }
        #expect(try db.querySingle("SELECT abs(x) FROM t WHERE id = ?", bindings: [.integer(2)]) == [.integer(5)])
        #expect(try db.querySingle("SELECT abs(x) FROM t WHERE id = ?", bindings: [.integer(9)]) == nil)
    }
}

extension SyncTests {
@Suite("ReadErrorInSync", .serialized)
@MainActor
struct ReadErrorInSyncTests {
    let stack = SyncTestStack()

    private func names(_ context: NSManagedObjectContext) -> Set<String> {
        context.reset()
        return Set(stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String })
    }

    private func cloudFiles() throws -> Set<String> {
        Set(try FileManager.default.subpathsOfDirectory(atPath: stack.cloudRootDir))
    }

    private func add(_ name: String, in context: NSManagedObjectContext) {
        let parent = stack.insertParent(name: name, in: context)
        parent.setValue(Data(name.utf8) + Data(repeating: 7, count: 12_000), forKey: "data")
        stack.save(context)
    }

    /// Both devices hold a baseline, events of both, and data files, and are in step.
    private func fleetInStep() async throws -> Set<String> {
        add("a", in: stack.context1)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        for i in 0..<3 {
            add("one\(i)", in: stack.context1)
            add("two\(i)", in: stack.context2)
            try await stack.syncChangesAndSuppressRebase()
        }
        try await stack.syncChangesAndSuppressRebase()
        let all: Set<String> = ["a", "one0", "one1", "one2", "two0", "two1", "two2"]
        try #require(names(stack.context1) == all && names(stack.context2) == all)
        return all
    }

    /// The number of steps is not fixed: a sync with a failed read can still complete the merge
    /// that the syncs before it repeated, and the syncs after it are shorter. The sweep then goes
    /// on at the same step with a new fleet, and ends when a sync of a new fleet has no such step.
    @Test("A read that fails anywhere in a sync removes nothing from the cloud", arguments: ReadFault.Kind.allCases)
    fileprivate func cloudKeepsItsFiles(kind: ReadFault.Kind) async throws {
        var fleet = self
        var all = try await fleet.fleetInStep()
        var fault = try ReadFault(fleet.stack.ensemble2.eventStore)
        fault.count()
        try await fleet.stack.syncEnsembleAndSuppressRebase(fleet.stack.ensemble2)
        let healthySteps = fault.steps
        fault.stop()
        var isNewFleet = true
        var failures = 0
        var reached = 0

        while true {
            let position = reached + 1
            try #require(position <= 2 * healthySteps, "failed reads make the later syncs longer: the sweep would not end")
            let ensemble = fleet.stack.ensemble2
            let before = try fleet.cloudFiles()
            fault.fail(at: position, kind)
            var failed = false
            do { try await fleet.stack.syncEnsembleAndSuppressRebase(ensemble) } catch { failed = true }
            let steps = fault.steps
            let sql = fault.failedSQL.first ?? "none"
            fault.stop()
            let lost = before.subtracting(try fleet.cloudFiles())
            #expect(lost.isEmpty, "step \(position) of \(steps): \(sql)")

            if sql == "none" {
                // Only a sync that completed, with fewer steps, may end without the fault.
                try #require(!failed && steps < position, "no read failed at step \(position) of \(steps)")
                try await fleet.expectInStep(all)
                if isNewFleet { break }
                fleet = ReadErrorInSyncTests()
                all = try await fleet.fleetInStep()
                fault = try ReadFault(fleet.stack.ensemble2.eventStore)
                isNewFleet = true
                continue
            }
            isNewFleet = false
            reached = position
            if failed { failures += 1 }
            // With every later read failing too, no sync can report success.
            if kind == .fromThenOn { #expect(failed, "step \(position) of \(steps): \(sql)") }
        }
        // The count of a healthy sync does not vary: nothing in this fleet is random.
        #expect(healthySteps > 200)
        #expect(reached >= healthySteps)
        #expect(failures > reached / 2)
    }

    private func expectInStep(_ all: Set<String>) async throws {
        try await stack.syncChangesAndSuppressRebase()
        #expect(names(stack.context1) == all)
        #expect(names(stack.context2) == all)
    }

    @Test("A sync that cannot read the events in its clean-up fails, and removes nothing from the cloud")
    func cleanUpFails() async throws {
        let all = try await fleetInStep()
        let fault = try ReadFault(stack.ensemble2.eventStore)
        nonisolated(unsafe) var position = Int.max
        let token = NotificationCenter.default.addObserver(forName: .coreDataEnsembleDidMakeProgressWithActivity, object: stack.ensemble2, queue: nil) { note in
            guard note.userInfo?[EnsembleNotificationKey.activityPhase] as? UInt == SyncingPhase.fileDeletion.rawValue else { return }
            fault.fail(at: position, .once)
        }
        defer { NotificationCenter.default.removeObserver(token) }
        try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2)
        let steps = fault.steps
        fault.stop()
        try #require(steps > 10)

        for step in 1...steps {
            let before = try cloudFiles()
            position = step
            await #expect("step \(step) of \(steps)") { try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2) } throws: { isReadError($0) }
            #expect(fault.failedSQL.count == 1)
            fault.stop()
            #expect(try cloudFiles().isSuperset(of: before), "step \(step) of \(steps)")
        }
        position = .max
        try await stack.syncChangesAndSuppressRebase()
        #expect(names(stack.context1) == all)
        #expect(names(stack.context2) == all)
    }

    @Test("The sweep of local data files fails when it cannot read the names in use, and deletes nothing", arguments: 1...3)
    func dataFileSweep(position: Int) async throws {
        _ = try await fleetInStep()
        let store = stack.ensemble2.eventStore
        let before = store.previouslyReferencedDataFilenames
        try #require(before.count > 3)
        let fault = try ReadFault(store)
        fault.fail(at: position, .once, in: "FROM data_files")
        #expect { try store.removeUnreferencedDataFiles() } throws: { isReadError($0) }
        fault.stop()
        #expect(store.previouslyReferencedDataFilenames == before)
        try store.removeUnreferencedDataFiles()
        #expect(store.previouslyReferencedDataFilenames == before)
    }

    @Test("The choice of events to merge fails when any of its reads fails")
    func integrableEvents() async throws {
        _ = try await fleetInStep()
        let store = stack.ensemble2.eventStore
        let manager = RevisionManager(eventStore: store)
        manager.managedObjectModels = stack.ensemble2.managedObjectModels
        manager.reportsHeldBackEvents = true
        let events = try store.fetchNonBaselineEvents()
        let fault = try ReadFault(store)
        fault.count()
        let good = try manager.integrableEvents(from: events)
        let steps = fault.steps
        try #require(good.events.count == events.count && steps > 20)
        for position in 1...steps {
            fault.fail(at: position, .once)
            #expect("step \(position) of \(steps)") { _ = try manager.integrableEvents(from: events) } throws: { isReadError($0) }
        }
        fault.stop()
    }

    /// A full integration deletes each object that the events it was given do not insert. So
    /// the app loses objects when a read error leaves events out, or turns the merge of a few
    /// new events into a full integration part way.
    @Test("A read that fails anywhere in a merge fails the merge or changes nothing in the app's store", arguments: [false, true], ReadFault.Kind.allCases)
    fileprivate func appKeepsItsObjects(fullIntegration: Bool, kind: ReadFault.Kind) async throws {
        _ = try await fleetInStep()
        // The last value of "a", and the deletion, are only in events after the baseline.
        stack.fetchParent(named: "a", in: stack.context2)?.setValue(9.0, forKey: "doubleProperty")
        stack.context2.delete(try #require(stack.fetchParent(named: "two0", in: stack.context2)))
        stack.save(stack.context2)
        try await stack.syncChangesAndSuppressRebase()
        let store = stack.ensemble2.eventStore
        let storeId = try #require(store.persistentStoreIdentifier)
        let mergesBefore = Set(try store.fetchEvents(types: [.merge], persistentStoreIdentifier: storeId).map(\.id))
        add("new", in: stack.context1)
        try await stack.syncChangesAndSuppressRebase()

        func values() -> [String: Double] {
            stack.context2.reset()
            return Dictionary(stack.fetchParents(in: stack.context2).map { ($0.value(forKey: "name") as? String ?? "", $0.value(forKey: "doubleProperty") as? Double ?? 0) }, uniquingKeysWith: { _, _ in -1 })
        }
        // Without its merge event, the device merges the event of "new" again.
        func forgetLastMerge() throws {
            for event in try store.fetchEvents(types: [.merge], persistentStoreIdentifier: storeId) where !mergesBefore.contains(event.id) {
                try store.deleteEvent(id: event.id)
            }
            store.needsFullIntegration = fullIntegration
        }
        let expected = values()
        try #require(expected.count == 7 && expected["a"] == 9 && expected["two0"] == nil && expected["new"] != nil)

        let integrator = EventIntegrator(storeURL: stack.testStoreURL2, managedObjectModel: stack.model2, eventStore: store)
        let fault = try ReadFault(store)
        try forgetLastMerge()
        fault.count()
        try await integrator.mergeEvents()
        let steps = fault.steps
        let sqlOfSteps = fault.stepSQL
        fault.stop()
        try #require(values() == expected && steps > 100)

        // Every step of a full integration takes over a minute. Of steps in a row with the same
        // SQL take every second one, and always the first, so that no kind of read is missed.
        var positions: [Int] = []
        var runLength = 0
        for (index, sql) in sqlOfSteps.enumerated() {
            runLength = index > 0 && sql == sqlOfSteps[index - 1] ? runLength + 1 : 0
            let isChosen = kind == .fromThenOn ? index % 7 == 0 : !fullIntegration || runLength % 2 == 0
            if isChosen { positions.append(index + 1) }
        }
        var failures = 0
        for position in positions {
            try forgetLastMerge()
            fault.fail(at: position, kind)
            do { try await integrator.mergeEvents() } catch { failures += 1 }
            let sql = fault.failedSQL.first ?? "none"
            fault.stop()
            #expect(sql != "none", "no read failed at step \(position) of \(steps)")
            #expect(values() == expected, "step \(position) of \(steps): \(sql)")
            if values() != expected {
                // Put the app's store right again for the next step.
                store.needsFullIntegration = true
                try await integrator.mergeEvents()
                try #require(values() == expected)
            }
        }
        #expect(failures > 0)
    }

    // MARK: Saves

    private func large(_ byte: UInt8) -> Data { Data(repeating: byte, count: 12_000) }

    /// Adds two objects with large data, and gives two objects new large data.
    private func saveWithLargeData(_ byte: UInt8) throws {
        for (i, name) in ["one0", "one1"].enumerated() {
            try #require(stack.fetchParent(named: name, in: stack.context2)).setValue(large(byte) + Data([UInt8(i)]), forKey: "data")
        }
        for i in 0..<2 {
            stack.insertParent(name: "new\(byte)-\(i)", in: stack.context2).setValue(large(byte) + Data([UInt8(10 + i)]), forKey: "data")
        }
        stack.save(stack.context2)
    }

    /// The names in the changes, the rows of `data_files` and the files on disk.
    private func expectEveryDataFileIsReferenced(_ store: EventStore, _ comment: Comment) throws {
        for event in try store.fetchNonBaselineEvents() {
            let named = Set(try store.fetchObjectChanges(eventId: event.id).flatMap { $0.propertyChangeValues ?? [] }.compactMap(\.filename))
            #expect(try store.dataFileFilenames(eventIds: [event.id]) == named, comment)
            #expect(named.isSubset(of: store.allDataFilenames), comment)
        }
    }

    /// Without its row, a data file counts as not in use: the next sync deletes it before the
    /// upload, and every device gets an empty value.
    @Test("A save keeps its data files when the table of data files cannot be read")
    func saveWhileDataFilesCannotBeRead() async throws {
        _ = try await fleetInStep()
        let store = stack.ensemble2.eventStore
        let fault = try ReadFault(store)
        fault.fail(at: 1, .once, in: "FROM data_files")
        try saveWithLargeData(50)
        fault.stop()
        try expectEveryDataFileIsReferenced(store, "after the save")
        #expect(try store.dataFileFilenames(eventIds: [try #require(try store.fetchNonBaselineEvents().last).id]).count == 4)

        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            for (name, last) in [("one0", 0), ("one1", 1), ("new50-0", 10), ("new50-1", 11)] {
                #expect(stack.fetchParent(named: name, in: context)?.value(forKey: "data") as? Data == large(50) + Data([UInt8(last)]), "\(name)")
            }
        }
    }

    /// Known limit: a read error can leave a change, or the whole save, out of the history.
    /// But a change that is in the history has its data, on every device.
    @Test("A read that fails anywhere in a save leaves no change without its data file")
    func saveDuringReadError() async throws {
        _ = try await fleetInStep()
        let store = stack.ensemble2.eventStore
        let fault = try ReadFault(store)
        fault.count()
        try saveWithLargeData(100)
        let steps = fault.steps
        fault.stop()
        try #require(steps > 10 && steps < 100)
        for position in 1...steps {
            fault.fail(at: position, .once)
            try saveWithLargeData(UInt8(100 + position))
            #expect(!fault.failedSQL.isEmpty, "no read failed at step \(position) of \(steps)")
            let sql = fault.failedSQL.first ?? "none"
            fault.stop()
            try expectEveryDataFileIsReferenced(store, "step \(position) of \(steps): \(sql)")
        }
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            let parents = stack.fetchParents(in: context)
            #expect(parents.count > 7)
            for parent in parents {
                #expect(((parent.value(forKey: "data") as? Data)?.count ?? 0) > 12_000, "\(parent.value(forKey: "name") ?? "?")")
            }
        }
    }

    // MARK: States that are not errors

    @Test("A failed read does not forget which baseline the app's store was made from")
    func baselineOfStoreIsKept() async throws {
        _ = try await fleetInStep()
        let store = stack.ensemble2.eventStore
        let baseline = try #require(store.identifierOfBaselineUsedToConstructStore)
        let fault = try ReadFault(store)
        fault.fail(at: 1, .once)
        store.updateIdentifierOfBaselineUsedToConstructStore()
        #expect(fault.failedSQL.count == 1)
        fault.stop()
        #expect(store.identifierOfBaselineUsedToConstructStore == baseline)

        // No baseline is an answer, not an error.
        try store.deleteEvents(ids: store.fetchBaselineEvents().map(\.id))
        store.updateIdentifierOfBaselineUsedToConstructStore()
        #expect(store.identifierOfBaselineUsedToConstructStore == nil)
    }

    /// These rows do not go away, so a throw for them would stop the device for good.
    @Test("An event without revisions and an identifier without an address do not stop a merge", arguments: [false, true])
    func permanentStatesDoNotThrow(fullIntegration: Bool) async throws {
        var all = try await fleetInStep()
        let store = stack.ensemble2.eventStore
        let event = try store.insertEvent(uniqueIdentifier: UUID().uuidString, type: .save, timestamp: 1, globalCount: 1)
        let identifier = try store.insertGlobalIdentifier(globalIdentifier: "no address", nameOfEntity: "Parent", storeURI: nil)
        try store.insertObjectChange(type: .update, nameOfEntity: "Parent", eventId: event.id, globalIdentifierId: identifier.id, propertyChanges: [])
        try #require(try store.fetchEventRevision(eventId: event.id) == nil)

        for name in ["later0", "later1"] {
            add(name, in: stack.context1)
            all.insert(name)
            store.needsFullIntegration = fullIntegration
            try await stack.syncChangesAndSuppressRebase()
            #expect(names(stack.context2) == all)
            #expect(names(stack.context1) == all)
        }
    }
}
}
