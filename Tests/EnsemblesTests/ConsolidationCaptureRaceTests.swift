import Testing
import Foundation
@_spi(Testing) import Ensembles

// A save capture (the app's saving thread) and baseline consolidation (the
// operation queue) share one SQLiteDatabase connection. Two faults followed:
// an insert read its rowid as a second call, so another thread's insert in the
// gap gave it that row's id; and consolidation wrote outside any transaction,
// so its writes ran inside a capture's open transaction and vanished when the
// capture rolled back. Consolidation was also not atomic against a kill.
@Suite("ConsolidationCaptureRace", .serialized)
struct ConsolidationCaptureRaceTests {

    struct CaptureFailed: Error {}

    let setup: TestEventStoreSetup
    var eventStore: EventStore { setup.eventStore }

    init() throws {
        PropertyChangeValue.registerTransformer()
        setup = try TestEventStoreSetup()
    }

    // MARK: - Rowid read in the same lock hold as the insert

    /// Puts one other insert exactly between an insert and the reading of its rowid.
    private func insertAnotherRowAfterNextStatement(_ insert: @escaping () throws -> Void) {
        let db = eventStore.database!
        db.afterStatementForTesting = {
            db.afterStatementForTesting = nil
            try? insert()
        }
    }

    @Test("An insert returns its own row's id when another insert lands right after it")
    func insertReturnsItsOwnRowID() throws {
        let baseline = try setup.addBaselineEvents(storeId: "123", globalCounts: [1], revisions: [1]).last!
        let mineGID = try eventStore.insertGlobalIdentifier(globalIdentifier: "mine", nameOfEntity: "Parent")
        let otherGID = try eventStore.insertGlobalIdentifier(globalIdentifier: "other", nameOfEntity: "Parent")

        insertAnotherRowAfterNextStatement { [eventStore] in
            _ = try eventStore.insertObjectChange(type: .insert, nameOfEntity: "Parent", eventId: baseline.id, globalIdentifierId: otherGID.id)
        }
        let mine = try eventStore.insertObjectChange(type: .insert, nameOfEntity: "Parent", eventId: baseline.id, globalIdentifierId: mineGID.id)

        #expect(try eventStore.fetchObjectChange(id: mine.id)?.globalIdentifierId == mineGID.id, "the returned id is another row's")
    }

    @Test("A batch insert returns its own rows' ids when another insert lands right after it")
    func batchInsertReturnsItsOwnRowIDs() throws {
        let baseline = try setup.addBaselineEvents(storeId: "123", globalCounts: [1], revisions: [1]).last!
        let gids = try (0..<3).map { try eventStore.insertGlobalIdentifier(globalIdentifier: "g\($0)", nameOfEntity: "Parent") }
        let otherGID = try eventStore.insertGlobalIdentifier(globalIdentifier: "other", nameOfEntity: "Parent")

        insertAnotherRowAfterNextStatement { [eventStore] in
            _ = try eventStore.insertObjectChange(type: .insert, nameOfEntity: "Parent", eventId: baseline.id, globalIdentifierId: otherGID.id)
        }
        let ids = try eventStore.insertObjectChanges(gids.map { (type: .insert, nameOfEntity: "Parent", eventId: baseline.id, globalIdentifierId: $0.id, propertyChanges: nil) })

        let stored = try ids.map { try eventStore.fetchObjectChange(id: $0)?.globalIdentifierId }
        #expect(stored == gids.map(\.id), "ids \(ids) point at rows \(stored)")
    }

    @Test("A batch of global identifiers returns its own rows' ids when another insert lands right after it")
    func globalIdentifierBatchReturnsItsOwnRowIDs() throws {
        insertAnotherRowAfterNextStatement { [eventStore] in
            _ = try eventStore.insertGlobalIdentifier(globalIdentifier: "other", nameOfEntity: "Parent")
        }
        let ids = try eventStore.insertGlobalIdentifiers((0..<3).map { (globalIdentifier: "g\($0)", nameOfEntity: "Parent", storeURI: nil) })

        let stored = try ids.map { id in
            try eventStore.database!.querySingle("SELECT globalIdentifier FROM global_identifiers WHERE id = ?", bindings: [.integer(id)])?.first?.textValue
        }
        #expect(stored == ["g0", "g1", "g2"], "ids \(ids) point at rows \(stored)")
    }

    // MARK: - Consolidation in its own transaction

    /// Two concurrent baselines with different objects, so the merge moves rows.
    private func addTwoBaselinesToMerge(objectsEach: Int) throws {
        let baseline0 = try setup.addBaselineEvents(storeId: "123", globalCounts: [10], revisions: [10]).last!
        let baseline1 = try setup.addBaselineEvents(storeId: "234", globalCounts: [20], revisions: [10]).last!
        for i in 0..<objectsEach {
            let a = try eventStore.insertGlobalIdentifier(globalIdentifier: "a\(i)", nameOfEntity: "Parent")
            let b = try eventStore.insertGlobalIdentifier(globalIdentifier: "b\(i)", nameOfEntity: "Parent")
            try setup.objectChange(globalId: a, valuesByKey: ["date": NSDate(timeIntervalSince1970: 10)], event: baseline0)
            try setup.objectChange(globalId: b, valuesByKey: ["date": NSDate(timeIntervalSince1970: 20)], event: baseline1)
        }
    }

    private func objectChangeCount(_ db: SQLiteDatabase) throws -> Int64 {
        try db.queryScalar("SELECT COUNT(*) FROM object_changes") ?? -1
    }

    @Test("Consolidation that overlaps a failing capture transaction is not rolled back with it")
    func consolidationSurvivesAFailedCapture() throws {
        try addTwoBaselinesToMerge(objectsEach: 20)
        let consolidator = BaselineConsolidator(eventStore: eventStore, ensemble: nil)
        let ready = DispatchSemaphore(value: 0)
        let go = DispatchSemaphore(value: 0)
        let captureDone = DispatchSemaphore(value: 0)
        let consolidationDone = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var consolidationError: (any Error)?
        let store = eventStore

        // Real threads: transactionLock is owned per thread.
        let capture = Thread {
            _ = try? store.withTransaction {
                ready.signal()
                _ = go.wait(timeout: .now() + 0.5)
                throw CaptureFailed()
            }
            captureDone.signal()
        }
        let consolidation = Thread {
            guard ready.wait(timeout: .now() + 10) == .success else { consolidationDone.signal(); return }
            do { try consolidator.consolidateBaseline() } catch { consolidationError = error }
            go.signal()
            consolidationDone.signal()
        }
        capture.start()
        consolidation.start()
        #expect(captureDone.wait(timeout: .now() + 10) == .success, "capture thread did not finish")
        #expect(consolidationDone.wait(timeout: .now() + 10) == .success, "consolidation thread did not finish")

        #expect(consolidationError == nil)
        let baselines = try eventStore.fetchBaselineEvents()
        #expect(baselines.count == 1, "consolidation reported success but \(baselines.count) baselines remain")
        #expect(try objectChangeCount(eventStore.database!) == 40)
    }

    @Test("A consolidation stopped part way leaves the store as it was, also as another connection sees it during the merge")
    func consolidationStoppedPartWayLeavesNothing() throws {
        try addTwoBaselinesToMerge(objectsEach: 20)
        let path = eventStore.database!.path
        let consolidator = BaselineConsolidator(eventStore: eventStore, ensemble: nil)
        nonisolated(unsafe) var seenDuringMerge: Int64 = -1
        nonisolated(unsafe) var baselinesSeenDuringMerge: Int64 = -1
        consolidator.afterFirstMergedInsertForTesting = {
            // What a kill at this point would leave behind: only committed state.
            let other = try SQLiteDatabase(path: path)
            defer { other.close() }
            seenDuringMerge = try other.queryScalar("SELECT COUNT(*) FROM object_changes") ?? -1
            baselinesSeenDuringMerge = try other.queryScalar("SELECT COUNT(*) FROM events") ?? -1
            throw CaptureFailed()
        }

        #expect(throws: CaptureFailed.self) { try consolidator.consolidateBaseline() }

        #expect(seenDuringMerge == 40, "a kill mid-merge would leave \(seenDuringMerge) object changes, not 40")
        #expect(baselinesSeenDuringMerge == 2)
        #expect(try eventStore.fetchBaselineEvents().count == 2)
        #expect(try objectChangeCount(eventStore.database!) == 40)
    }
}
