import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

@Suite("Rebaser", .serialized)
struct RebaserTests {

    let setup: TestEventStoreSetup
    let rebaser: Rebaser

    init() throws {
        let s = try TestEventStoreSetup()
        let r = Rebaser(eventStore: s.eventStore, ensemble: nil)
        setup = s
        rebaser = r
    }

    // MARK: - Should Rebase

    @Test("Empty event store does not need rebasing")
    func emptyEventStoreDoesNotNeedRebasing() throws {
        let should = try rebaser.shouldRebase()
        #expect(!should)
    }

    @Test("Event store with no baseline does not need rebasing")
    func eventStoreWithNoBaselineDoesNotNeedRebasing() throws {
        try setup.addEvents(type: .merge, storeId: "123", globalCounts: [0], revisions: [0])
        let should = try rebaser.shouldRebase()
        #expect(!should)
    }

    @Test("Event store with few events does not need rebasing")
    func eventStoreWithFewEventsDoesNotNeedRebasing() async throws {
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [0], revisions: [0])

        let baseline = baselines.last!
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "123", revisionNumber: 0, eventId: baseline.id, isEventRevision: false)

        try setup.addEvents(type: .merge, storeId: "123", globalCounts: [1, 2], revisions: [1, 2])

        let should = try rebaser.shouldRebase()
        #expect(!should)
    }

    // MARK: - Events that are not integrable

    private static let baselineCount: GlobalCount = 7000

    /// A baseline of this store that does not know store "old".
    private func addBaselineForStrandedTests() throws {
        try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [Self.baselineCount], revisions: [10])
    }

    /// Events of a store that the baseline does not name. They are not integrable,
    /// whatever revision they start at.
    private func addStrandedEvents(_ count: Int) throws {
        try setup.addEvents(type: .save, storeId: "old", globalCounts: (1...count).map { GlobalCount(4000 + $0) }, revisions: (1...count).map { RevisionNumber($0) })
    }

    private func addOwnEvents(_ range: ClosedRange<Int>) throws {
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: range.map { Self.baselineCount + GlobalCount($0) }, revisions: range.map { RevisionNumber(10 + $0) })
    }

    /// A customer's cloud held 150 such events. They kept the count over the limit, so
    /// every launch rebased and uploaded a new baseline of 41 files.
    @Test("Events that are not integrable do not force a rebase at every launch")
    func strandedEventsDoNotForceRebase() throws {
        try addBaselineForStrandedTests()
        try addStrandedEvents(200)

        for launch in 1...5 {
            try addOwnEvents(launch...launch)
            #expect(try !rebaser.shouldRebase())
            #expect(try !rebaser.metrics().isRebaseRecommended)
        }

        // The reported figure still counts every event, and none was deleted.
        #expect(try rebaser.metrics().eventCount == 206)
    }

    /// The other way to be stranded: the baseline knows the store up to revision 5,
    /// revisions 6 and 7 never arrived, and 8 onwards did.
    @Test("Events after a hole in their store's history do not force a rebase")
    func eventsAfterHoleDoNotForceRebase() throws {
        try addBaselineForStrandedTests()
        let baseline = try #require(try setup.fetchBaseline())
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "old", revisionNumber: 5, eventId: baseline.id, isEventRevision: false)
        try setup.addEvents(type: .save, storeId: "old", globalCounts: (8...207).map { GlobalCount(4000 + $0) }, revisions: (8...207).map { RevisionNumber($0) })
        // This device's own event knows "old" up to 5, as its baseline does.
        let own = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [Self.baselineCount + 1], revisions: [11])
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "old", revisionNumber: 5, eventId: own[0].id, isEventRevision: false)
        #expect(try !rebaser.shouldRebase())

        // The missing two arrive: the same events count again.
        try setup.addEvents(type: .save, storeId: "old", globalCounts: [4006, 4007], revisions: [6, 7])
        #expect(try rebaser.shouldRebase())
    }

    @Test("Events that wait for a data file do not force a rebase")
    func eventsWaitingForDataFileDoNotForceRebase() throws {
        try addBaselineForStrandedTests()
        try addOwnEvents(1...150)
        #expect(try rebaser.shouldRebase())

        // The first event now needs a file this device does not have, and the rest follow it.
        let first = try #require(try setup.eventStore.fetchNonBaselineEvents().first)
        let globalId = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "waiting", nameOfEntity: "Parent")
        let change = PropertyChangeValue(type: .attribute, propertyName: "data")
        change.filename = "missing-file"
        let object = try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "Parent", eventId: first.id, globalIdentifierId: globalId.id, propertyChanges: [change.toStoredPropertyChange()])
        try setup.eventStore.syncDataFiles(forObjectChangeId: object.id, propertyChanges: object.propertyChangeValues)
        #expect(try !rebaser.shouldRebase())
    }

    @Test("Events that can be folded still force a rebase", arguments: [0, 200])
    func foldableEventsStillForceRebase(strandedCount: Int) throws {
        try addBaselineForStrandedTests()
        if strandedCount > 0 { try addStrandedEvents(strandedCount) }
        try addOwnEvents(1...150)

        #expect(try rebaser.shouldRebase())
        try rebaser.rebase()
        try rebaser.deleteEventsPrecedingBaseline()

        #expect(try setup.fetchBaseline()!.globalCount > Self.baselineCount)
        #expect(try !rebaser.shouldRebase(), "one rebase is enough")
        let remainingStranded = try setup.eventStore.fetchNonBaselineEvents(forPersistentStoreIdentifier: "old", sinceRevisionNumber: -1).count
        #expect(remainingStranded == strandedCount, "stranded events are kept")
    }

    @Test("One event under the limit does not force a rebase by count alone")
    func limitIsUnchanged() throws {
        try addBaselineForStrandedTests()
        try addOwnEvents(1...99)
        // Baseline + 99 = 100, not over the suggesting limit of 100.
        #expect(try !rebaser.metrics().isRebaseRecommended)
        try addOwnEvents(100...100)
        #expect(try rebaser.metrics().isRebaseRecommended)
    }

    @Test("An event of an unknown model version leaves the decision to the full count, as before")
    func unknownModelVersionKeepsFullCount() throws {
        let ensemble = TestEnsemble()
        ensemble.managedObjectModels = [NSManagedObjectModel()]
        let rebaser = Rebaser(eventStore: setup.eventStore, ensemble: ensemble)
        try addBaselineForStrandedTests()
        try addOwnEvents(1...150)
        let newest = try setup.eventStore.fetchNonBaselineEvents().last!
        try setup.eventStore.updateEventModelVersion(id: newest.id, modelVersion: "md5-nomatch", modelVersionIdentifier: "x")

        #expect(try rebaser.shouldRebase())
    }

    // MARK: - Rebase

    @Test("Rebasing empty event store does not generate baseline")
    func rebasingEmptyEventStoreDoesNotGenerateBaseline() async throws {
        try rebaser.rebase()

        let events = try setup.fetchStoreModEvents()
        #expect(events.count == 0)
    }

    @Test("Revisions for rebasing with store not in baseline")
    func revisionsForRebasingWithStoreNotInBaseline() async throws {
        try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [2], revisions: [110])
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [4, 5], revisions: [111, 112])
        try setup.addEvents(type: .save, storeId: "123", globalCounts: [3, 4, 5], revisions: [0, 1, 2])

        try rebaser.rebase()

        let events = try setup.fetchStoreModEvents()
        // Should only clean up one event from storeId. "123" is ignored (not in baseline).
        #expect(events.count == 5)

        let baseline = try setup.fetchBaseline()!
        let revSet = try setup.eventStore.revisionSet(forEventId: baseline.id)
        let revForStore1 = revSet.revision(forPersistentStoreIdentifier: setup.persistentStoreIdentifier)
        let revFor123 = revSet.revision(forPersistentStoreIdentifier: "123")
        #expect(baseline.globalCount == 4)
        #expect(revForStore1?.revisionNumber == 111)
        #expect(revFor123 == nil)
    }

    @Test("Global count of new baseline")
    func globalCountOfNewBaseline() async throws {
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20, 21], revisions: [111, 112])

        let baseline = baselines.last!
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "123", revisionNumber: 1, eventId: baseline.id, isEventRevision: false)

        try setup.addEvents(type: .save, storeId: "123", globalCounts: [16, 30], revisions: [2, 3])

        try rebaser.rebase()

        let rebasedBaseline = try setup.fetchBaseline()!
        let baselineGlobalCount = rebasedBaseline.globalCount
        #expect(baselineGlobalCount > 10)
        #expect(baselineGlobalCount < 30)
    }

    /// Rebases the same events as `globalCountOfNewBaseline` and returns the
    /// "model was nil" error lines the rebase logged, and the new baseline's count.
    private func rebaseCapturingModelNilWarnings(ensemble: TestEnsemble?) throws -> (warnings: [String], baselineGlobalCount: GlobalCount) {
        let rebaser = Rebaser(eventStore: setup.eventStore, ensemble: ensemble)
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20, 21], revisions: [111, 112])
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "123", revisionNumber: 1, eventId: baselines.last!.id, isEventRevision: false)
        try setup.addEvents(type: .save, storeId: "123", globalCounts: [16, 30], revisions: [2, 3])

        let captured = CapturedLogLines()
        try LogCapture.$observer.withValue({ message, level in
            if level == .error, message.contains("model in RevisionManager was nil") { captured.append(message) }
        }) {
            try rebaser.rebase()
        }
        return (captured.lines, try setup.fetchBaseline()!.globalCount)
    }

    @Test("A rebase with a model logs no 'model was nil' error")
    func rebaseWithModelLogsNoModelNilError() throws {
        let ensemble = TestEnsemble()
        ensemble.managedObjectModels = [NSManagedObjectModel()]
        let result = try rebaseCapturingModelNilWarnings(ensemble: ensemble)
        #expect(result.warnings.isEmpty)
        // Same cut as without a model: the baseline count is unchanged by the fix.
        #expect(result.baselineGlobalCount > 10)
        #expect(result.baselineGlobalCount < 30)
    }

    @Test("The cut ignores an event of an unknown model version, as in Ensembles 2")
    func cutIgnoresUnknownModelVersion() throws {
        // Pins the deliberate choice in globalCountForNewBaseline: no model checks
        // there. With checks, this event would make the cut 0 and nothing would rebase.
        let ensemble = TestEnsemble()
        ensemble.managedObjectModels = [NSManagedObjectModel()]
        let rebaser = Rebaser(eventStore: setup.eventStore, ensemble: ensemble)
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20, 21], revisions: [111, 112])
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "123", revisionNumber: 1, eventId: baselines.last!.id, isEventRevision: false)
        let others = try setup.addEvents(type: .save, storeId: "123", globalCounts: [16, 30], revisions: [2, 3])
        try setup.eventStore.updateEventModelVersion(id: others.last!.id, modelVersion: "md5-nomatch", modelVersionIdentifier: "x")

        try rebaser.rebase()

        let count = try setup.fetchBaseline()!.globalCount
        #expect(count > 10)
        #expect(count < 30)
    }

    /// Checks the log capture itself, so `rebaseWithModelLogsNoModelNilError` cannot
    /// pass because nothing was captured. It passes with or without the fix (the merge step logs too).
    @Test("Control: a rebase with no ensemble does log 'model was nil'")
    func rebaseWithoutEnsembleLogsModelNilError() throws {
        let result = try rebaseCapturingModelNilWarnings(ensemble: nil)
        #expect(!result.warnings.isEmpty)
    }

    @Test("Deleting redundant events")
    func deletingRedundantEvents() async throws {
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [0], revisions: [10])

        let baseline = baselines.last!
        try setup.eventStore.insertRevision(persistentStoreIdentifier: "123", revisionNumber: 5, eventId: baseline.id, isEventRevision: false)

        try setup.addEvents(type: .save, storeId: "123", globalCounts: [1, 2, 3, 4], revisions: [3, 4, 5, 6])
        try setup.addEvents(type: .merge, storeId: setup.persistentStoreIdentifier, globalCounts: [1, 2, 3, 4], revisions: [9, 10, 11, 12])

        try rebaser.deleteEventsPrecedingBaseline()

        let types: [StoreModificationEventType] = [.save, .merge]
        let events123 = try setup.eventStore.fetchEvents(types: types, persistentStoreIdentifier: "123")
        let eventsStore1 = try setup.eventStore.fetchEvents(types: types, persistentStoreIdentifier: setup.persistentStoreIdentifier)

        #expect(events123.count == 1)
        #expect(eventsStore1.count == 2)
    }

    // MARK: - Rebasing Object Changes

    @Test("Rebasing attribute")
    func rebasingAttribute() async throws {
        PropertyChangeValue.registerTransformer()
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        let event1 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20], revisions: [111]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [25], revisions: [112])

        let baseline = baselines.last!

        let globalId1 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "unique", nameOfEntity: "A")

        let value1 = PropertyChangeValue(type: .attribute, propertyName: "property")
        value1.value = NSNumber(value: 10)
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: baseline.id, globalIdentifierId: globalId1.id, propertyChanges: [value1.toStoredPropertyChange()])

        let value2 = PropertyChangeValue(type: .attribute, propertyName: "property")
        value2.value = NSNumber(value: 11)
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: event1.id, globalIdentifierId: globalId1.id, propertyChanges: [value2.toStoredPropertyChange()])

        try rebaser.rebase()

        let rebasedBaseline = try setup.fetchBaseline()!
        let changes = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline.id)
        #expect(changes.count == 1)

        let values = changes.first?.propertyChangeValues ?? []
        let value = values.last!
        #expect(value.value == StoredValue.int(11))
    }

    @Test("Rebasing attribute with same global ID but different entity")
    func rebasingAttributeWithDifferentEntity() async throws {
        PropertyChangeValue.registerTransformer()
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        let event1 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20], revisions: [111]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [25], revisions: [112])

        let baseline = baselines.last!

        let globalId1 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "unique", nameOfEntity: "A")

        let value1 = PropertyChangeValue(type: .attribute, propertyName: "property")
        value1.value = NSNumber(value: 10)
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: baseline.id, globalIdentifierId: globalId1.id, propertyChanges: [value1.toStoredPropertyChange()])

        let globalId2 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "unique", nameOfEntity: "B")

        let value2 = PropertyChangeValue(type: .attribute, propertyName: "property")
        value2.value = NSNumber(value: 11)
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "B", eventId: event1.id, globalIdentifierId: globalId2.id, propertyChanges: [value2.toStoredPropertyChange()])

        try rebaser.rebase()

        let rebasedBaseline = try setup.fetchBaseline()!
        let changes = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline.id)
        #expect(changes.count == 2)
    }

    @Test("Rebasing to-many relationship")
    func rebasingToManyRelationship() async throws {
        PropertyChangeValue.registerTransformer()
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        let event1 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20], revisions: [111]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [21], revisions: [112])
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [22], revisions: [113])
        let event2 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [23], revisions: [114]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [24], revisions: [115])

        let baseline = baselines.last!

        let globalId1 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "unique", nameOfEntity: "A")

        // Baseline change
        let value1 = PropertyChangeValue(type: .toManyRelationship, propertyName: "property")
        value1.addedIdentifiers = Set(["11", "12", "13"] as [AnyHashable])
        value1.removedIdentifiers = Set<AnyHashable>()
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: baseline.id, globalIdentifierId: globalId1.id, propertyChanges: [value1.toStoredPropertyChange()])

        // First event change
        let value2 = PropertyChangeValue(type: .toManyRelationship, propertyName: "property")
        value2.addedIdentifiers = Set(["21", "22"] as [AnyHashable])
        value2.removedIdentifiers = Set(["11"] as [AnyHashable])
        try setup.eventStore.insertObjectChange(type: .update, nameOfEntity: "A", eventId: event1.id, globalIdentifierId: globalId1.id, propertyChanges: [value2.toStoredPropertyChange()])

        // Second event change
        let value3 = PropertyChangeValue(type: .toManyRelationship, propertyName: "property")
        value3.addedIdentifiers = Set(["11", "33"] as [AnyHashable])
        value3.removedIdentifiers = Set(["12", "22"] as [AnyHashable])
        try setup.eventStore.insertObjectChange(type: .update, nameOfEntity: "A", eventId: event2.id, globalIdentifierId: globalId1.id, propertyChanges: [value3.toStoredPropertyChange()])

        // First rebase: events up to globalCount ~20
        try rebaser.rebase()

        let rebasedBaseline1 = try setup.fetchBaseline()!
        let changes1 = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline1.id)
        #expect(changes1.count == 1)

        let change1 = changes1.first!
        let values1 = change1.propertyChangeValues ?? []
        #expect(values1.count == 1)
        #expect(change1.type == .insert)

        let v1 = values1.last!
        #expect(v1.type == PropertyChangeType.toManyRelationship.rawValue)

        let expectedAdded1 = Set(["12", "13", "21", "22"])
        #expect(Set(v1.addedIdentifiers ?? []) == expectedAdded1)
        #expect(Set(v1.removedIdentifiers ?? []).isEmpty)

        // Second rebase: events up to globalCount ~23
        try rebaser.rebase()

        let rebasedBaseline2 = try setup.fetchBaseline()!
        let changes2 = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline2.id)
        #expect(changes2.count == 1)

        let change2 = changes2.first!
        let values2 = change2.propertyChangeValues ?? []
        #expect(values2.count == 1)
        #expect(change2.type == .insert)

        let v2 = values2.last!
        #expect(v2.type == PropertyChangeType.toManyRelationship.rawValue)

        let expectedAdded2 = Set(["11", "13", "21", "33"])
        #expect(Set(v2.addedIdentifiers ?? []) == expectedAdded2)
        #expect(Set(v2.removedIdentifiers ?? []).isEmpty)
    }

    @Test("Rebasing ordered to-many relationship")
    func rebasingOrderedToManyRelationship() async throws {
        PropertyChangeValue.registerTransformer()
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        let event1 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20], revisions: [111]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [25], revisions: [112])

        let baseline = baselines.last!

        let globalId1 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "unique", nameOfEntity: "A")

        // Baseline change
        let value1 = PropertyChangeValue(type: .orderedToManyRelationship, propertyName: "property")
        value1.addedIdentifiers = Set(["11", "12"] as [AnyHashable])
        value1.removedIdentifiers = Set<AnyHashable>()
        value1.movedIdentifiersByIndex = [0: "11", 1: "12"]
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: baseline.id, globalIdentifierId: globalId1.id, propertyChanges: [value1.toStoredPropertyChange()])

        // Event change
        let value2 = PropertyChangeValue(type: .orderedToManyRelationship, propertyName: "property")
        value2.addedIdentifiers = Set(["21", "13"] as [AnyHashable])
        value2.removedIdentifiers = Set(["11", "22"] as [AnyHashable])
        value2.movedIdentifiersByIndex = [0: "21", 1: "13", 2: "17", 3: "666"]
        try setup.eventStore.insertObjectChange(type: .update, nameOfEntity: "A", eventId: event1.id, globalIdentifierId: globalId1.id, propertyChanges: [value2.toStoredPropertyChange()])

        try rebaser.rebase()

        let rebasedBaseline = try setup.fetchBaseline()!
        let changes = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline.id)
        #expect(changes.count == 1)

        let change = changes.first!
        let values = change.propertyChangeValues ?? []
        #expect(values.count == 1)
        #expect(change.type == .insert)

        let value = values.last!
        #expect(value.type == PropertyChangeType.orderedToManyRelationship.rawValue)

        let expectedAdded = Set(["12", "21", "13"])
        #expect(Set(value.addedIdentifiers ?? []) == expectedAdded)
        #expect(Set(value.removedIdentifiers ?? []).isEmpty)

        let expectedMoved: [String: String] = ["0": "21", "1": "12", "2": "13"]
        #expect(value.movedIdentifiersByIndex == expectedMoved)
    }

    // MARK: - External Data Files

    /// A baseline insert is updated by a later save event that references an
    /// external data file (e.g. an image). After rebasing, the merged baseline
    /// change must keep the data_files reference so the file survives the
    /// removeUnreferencedDataFiles() cleanup. Regression test for external data
    /// (images) disappearing after a rebase.
    @Test("Rebasing preserves external data file references")
    func rebasingPreservesExternalDataFiles() async throws {
        PropertyChangeValue.registerTransformer()
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        let event1 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20], revisions: [111]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [25], revisions: [112])

        let baseline = baselines.last!
        let globalId1 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "unique", nameOfEntity: "A")

        // Baseline change: a plain attribute, no data file yet.
        let baselineValue = PropertyChangeValue(type: .attribute, propertyName: "name")
        baselineValue.value = NSString(string: "before")
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: baseline.id, globalIdentifierId: globalId1.id, propertyChanges: [baselineValue.toStoredPropertyChange()])

        // Save event change: the same object gains an external data file (image data).
        let imageData = Data("PRETEND-IMAGE-BYTES".utf8)
        let filename = try #require(setup.eventStore.storeData(inFile: imageData))
        var imageChange = StoredPropertyChange(type: PropertyChangeType.attribute.rawValue, propertyName: "image")
        imageChange.filename = filename
        try setup.eventStore.insertObjectChange(type: .update, nameOfEntity: "A", eventId: event1.id, globalIdentifierId: globalId1.id, propertyChanges: [imageChange])

        try rebaser.rebase()

        // The merged baseline change should still reference the data file...
        let rebasedBaseline = try setup.fetchBaseline()!
        let changes = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline.id)
        #expect(changes.count == 1)
        let mergedChange = try #require(changes.first)
        let dataFiles = try setup.eventStore.fetchDataFiles(objectChangeId: mergedChange.id)
        #expect(dataFiles.map(\.filename).contains(filename))

        // ...so the cleanup pass must NOT remove the on-disk file.
        try setup.eventStore.removeUnreferencedDataFiles()
        #expect(setup.eventStore.data(forFile: filename) != nil)
    }

    /// The same object exists in two baselines, and the version being merged in
    /// carries an external data file. After rebasing both into one baseline, the
    /// merged change must keep the data_files reference.
    @Test("Rebasing a new insert carries its external data file references")
    func rebasingNewInsertCarriesDataFiles() async throws {
        PropertyChangeValue.registerTransformer()
        let baselines = try setup.addEvents(type: .baseline, storeId: setup.persistentStoreIdentifier, globalCounts: [10], revisions: [110])
        let event1 = try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [20], revisions: [111]).last!
        try setup.addEvents(type: .save, storeId: setup.persistentStoreIdentifier, globalCounts: [25], revisions: [112])

        let baseline = baselines.last!
        _ = baseline

        // Object only appears in the save event (no matching baseline change), and
        // it references an external data file on insert.
        let globalId1 = try setup.eventStore.insertGlobalIdentifier(globalIdentifier: "newObject", nameOfEntity: "A")
        let imageData = Data("ANOTHER-IMAGE".utf8)
        let filename = try #require(setup.eventStore.storeData(inFile: imageData))
        var imageChange = StoredPropertyChange(type: PropertyChangeType.attribute.rawValue, propertyName: "image")
        imageChange.filename = filename
        try setup.eventStore.insertObjectChange(type: .insert, nameOfEntity: "A", eventId: event1.id, globalIdentifierId: globalId1.id, propertyChanges: [imageChange])

        try rebaser.rebase()

        let rebasedBaseline = try setup.fetchBaseline()!
        let changes = try setup.eventStore.fetchObjectChanges(eventId: rebasedBaseline.id)
        let mergedChange = try #require(changes.first { $0.globalIdentifierId == globalId1.id })
        let dataFiles = try setup.eventStore.fetchDataFiles(objectChangeId: mergedChange.id)
        #expect(dataFiles.map(\.filename).contains(filename))

        try setup.eventStore.removeUnreferencedDataFiles()
        #expect(setup.eventStore.data(forFile: filename) != nil)
    }
}

/// Collects log lines from `LogCapture.observer`, which may be called on any thread.
private final class CapturedLogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        storage.append(line)
    }

    var lines: [String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
