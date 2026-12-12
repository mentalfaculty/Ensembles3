import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// Which events a merge replays together.
///
/// The rule the integrator relies on: if an event is in the set, every event that it does not know is in the
/// set too. A replay of an old delete or an old update without the later events of another device gives that
/// device's object the old state again.
@Suite("ConcurrentEventsUnknownStore")
struct ConcurrentEventsUnknownStoreTests {

    let setup: TestEventStoreSetup
    let revisionManager: RevisionManager
    let storeA: String
    let storeB = "storeB"

    init() throws {
        setup = try TestEventStoreSetup(loadTestModel: true)
        storeA = setup.persistentStoreIdentifier
        revisionManager = RevisionManager(eventStore: setup.eventStore)
    }

    /// A baseline at revision 0 of A that also knows revision 0 of B.
    private func addBaseline(knowsB: Bool = true) throws {
        let baseline = try setup.addModEvent(store: storeA, revision: 0, globalCount: 0)
        try setup.eventStore.updateEventType(id: baseline.id, type: .baseline)
        if knowsB {
            try setup.eventStore.insertRevision(persistentStoreIdentifier: storeB, revisionNumber: 0, eventId: baseline.id, isEventRevision: false)
        }
    }

    /// An event of `store` at `revision`. `knows` is the revision of the other store that it has seen, or nil
    /// when it was saved before its device had merged anything of the other store.
    @discardableResult
    private func addEvent(_ store: String, _ revision: RevisionNumber, knows: RevisionNumber?) throws -> StoreModificationEvent {
        let event = try setup.addModEvent(store: store, revision: revision, globalCount: GlobalCount(revision))
        if let knows {
            let other = store == storeA ? storeB : storeA
            try setup.eventStore.insertRevision(persistentStoreIdentifier: other, revisionNumber: knows, eventId: event.id, isEventRevision: false)
        }
        return event
    }

    private func revisions(_ events: [StoreModificationEvent]) throws -> Set<String> {
        Set(try events.map { event in
            let revision = try #require(try setup.eventStore.fetchEventRevision(eventId: event.id))
            return "\(revision.persistentStoreIdentifier == storeA ? "A" : "B")\(revision.revisionNumber)"
        })
    }

    @Test("An event that knows nothing of a store brings in all of that store's events since the baseline")
    func unknownStoreCountsFromBaseline() throws {
        try addBaseline()
        let a1 = try addEvent(storeA, 1, knows: nil)      // device A, before it merged anything of B
        try addEvent(storeB, 1, knows: 0)
        try addEvent(storeB, 2, knows: 0)
        let b3 = try addEvent(storeB, 3, knows: 0)

        // B3 alone does not know A1, so A1 comes in. A1 knows no event of B, so B1 and B2 must come in too.
        let events = try revisionManager.recursivelyFetchStoreModificationEventsConcurrent(with: [b3])
        #expect(try revisions(events) == ["A1", "B1", "B2", "B3"])

        // The same in one step, when the input already holds both.
        let oneStep = try revisionManager.fetchStoreModificationEventsConcurrent(with: [a1, b3])
        #expect(try revisions(oneStep) == ["A1", "B1", "B2", "B3"])
    }

    @Test("A store that an event does not know, and that the baseline does not hold, counts from its first event")
    func unknownStoreNotInBaseline() throws {
        try addBaseline(knowsB: false)
        try addEvent(storeA, 1, knows: nil)
        try addEvent(storeB, 0, knows: 0)
        try addEvent(storeB, 1, knows: 0)
        let b2 = try addEvent(storeB, 2, knows: 0)

        let events = try revisionManager.recursivelyFetchStoreModificationEventsConcurrent(with: [b2])
        #expect(try revisions(events) == ["A1", "B0", "B1", "B2"])
    }

    @Test("Events that know each other's store bring in only what they do not know")
    func knownStoresAreUnchanged() throws {
        try addBaseline()
        try addEvent(storeA, 1, knows: 0)
        try addEvent(storeB, 1, knows: 0)
        try addEvent(storeB, 2, knows: 1)                 // B2 has merged A1
        let a2 = try addEvent(storeA, 2, knows: 2)        // A2 has merged B2
        let b3 = try addEvent(storeB, 3, knows: 1)        // B3 has not seen A2

        let events = try revisionManager.recursivelyFetchStoreModificationEventsConcurrent(with: [a2, b3])
        #expect(try revisions(events) == ["A2", "B3"])
    }
}
