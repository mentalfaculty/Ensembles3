import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {

/// Versions 3.0.0 to 3.3.0 could leave a device with a save and a merge event of its own
/// store that have one revision number (`MergeEventRevisionTests`). The upload takes the
/// event of a revision number, so the file for the save was written with the merge event's
/// content, under the save's name. No device has an event with that name's global count, so
/// every other device imported the file at every sync, stored one more copy of the merge
/// event, and removed the file as outdated; then the first device uploaded it again.
///
/// The state is made by hand here: one UPDATE gives a save the number of the merge event
/// before it. The tests of the real race are in `MergeEventRevisionTests`.
@Suite("RepeatedRevisionFile", .serialized)
@MainActor
struct RepeatedRevisionFileTests {
    let stack = SyncTestStack()

    private struct TwoEventsOfOneNumber {
        let save: StoreModificationEvent
        let merge: StoreModificationEvent
        let storeId: String
    }

    private func ownEvents(of ensemble: CoreDataEnsemble) throws -> [StoreModificationEvent] {
        let eventStore = ensemble.eventStore
        return try eventStore.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: try #require(eventStore.persistentStoreIdentifier))
    }

    /// Device 1 merges a change of device 2 and uploads its merge event. Then it saves an
    /// object "onlyOnDevice1". With `sameNumber`, the save gets the merge event's number.
    private func device1MergesThenSaves(sameNumber: Bool) async throws -> TwoEventsOfOneNumber {
        try await stack.attachStores()
        try await stack.syncChanges()
        stack.insertParent(name: "toMerge", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsemble(stack.ensemble2)
        try await stack.syncEnsemble(stack.ensemble1)
        stack.insertParent(name: "onlyOnDevice1", in: stack.context1)
        stack.save(stack.context1)

        let store1 = stack.ensemble1.eventStore
        let storeId = try #require(store1.persistentStoreIdentifier)
        let own = try ownEvents(of: stack.ensemble1)
        let merge = try #require(own.last { $0.type == .merge })
        let save = try #require(own.last { $0.type == .save })
        let mergeNumber = try #require(try store1.fetchEventRevision(eventId: merge.id)).revisionNumber
        // Control: the save came after the merge event, with the next number.
        try #require(try store1.fetchEventRevision(eventId: save.id)?.revisionNumber == mergeNumber + 1)
        if sameNumber {
            let changed = try #require(store1.database).execute("UPDATE revisions SET revisionNumber = ? WHERE eventId = ? AND isEventRevision = 1", bindings: [.integer(Int64(mergeNumber)), .integer(save.id)])
            try #require(changed == 1)
        }
        return TwoEventsOfOneNumber(save: save, merge: merge, storeId: storeId)
    }

    private func cloudEventFiles(withGlobalCount globalCount: GlobalCount, ofStore storeId: String) -> [String] {
        stack.contentsOfDirectory(atPath: stack.cloudEventsDir()).filter { $0.hasPrefix("\(globalCount)_\(storeId)_") }.sorted()
    }

    /// How many events device 2 holds with the unique identifier.
    private func copiesOnDevice2(of event: StoreModificationEvent) throws -> Int {
        try stack.ensemble2.eventStore.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: nil).filter { $0.uniqueIdentifier == event.uniqueIdentifier }.count
    }

    private func eventsFolder() -> URL {
        URL(fileURLWithPath: stack.cloudEventsDir(), isDirectory: true)
    }

    // MARK: - The device with the two events

    @Test("A device uploads no file for a save that has the number of another event that the upload takes")
    func noFileForTheSave() async throws {
        let events = try await device1MergesThenSaves(sameNumber: true)
        // Control: the merge event's file is in the cloud, and the upload takes that event.
        try #require(cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId).count == 1)

        for _ in 0..<3 {
            try await stack.syncEnsemble(stack.ensemble1)
            #expect(cloudEventFiles(withGlobalCount: events.save.globalCount, ofStore: events.storeId).isEmpty)
            try await stack.syncEnsemble(stack.ensemble2)
        }

        #expect(try copiesOnDevice2(of: events.merge) == 1)
        #expect(stack.detachErrors.isEmpty)
        // The two events are as they were on device 1.
        let own = try ownEvents(of: stack.ensemble1).map(\.uniqueIdentifier)
        #expect(own.contains(events.save.uniqueIdentifier) && own.contains(events.merge.uniqueIdentifier))
    }

    @Test("Control: a save with its own number is uploaded and reaches the other device")
    func fileForAnOrdinarySave() async throws {
        let events = try await device1MergesThenSaves(sameNumber: false)

        for _ in 0..<3 {
            try await stack.syncEnsemble(stack.ensemble1)
            #expect(cloudEventFiles(withGlobalCount: events.save.globalCount, ofStore: events.storeId).count == 1)
            try await stack.syncEnsemble(stack.ensemble2)
        }

        #expect(try copiesOnDevice2(of: events.save) == 1)
        #expect(try copiesOnDevice2(of: events.merge) == 1)
        stack.context2.refreshAllObjects()
        #expect(stack.fetchParent(named: "onlyOnDevice1", in: stack.context2) != nil)
    }

    /// The other direction. The upload takes the event whose revision row is the older one,
    /// and a merge event gets a new row when its revisions are set. So when the save was
    /// recorded before that, the upload takes the save, and the merge event is the one
    /// without a file.
    @Test("A device uploads no file for a merge event when the upload takes a save for its number, and the save reaches the other device")
    func noFileForTheMergeEventWhenTheUploadTakesTheSave() async throws {
        let events = try await device1MergesThenSaves(sameNumber: true)
        let store1 = stack.ensemble1.eventStore
        let database = try #require(store1.database)
        let number = try #require(try store1.fetchEventRevision(eventId: events.merge.id)).revisionNumber
        try #require(try database.execute("DELETE FROM revisions WHERE eventId = ? AND isEventRevision = 1", bindings: [.integer(events.merge.id)]) == 1)
        try #require(try database.execute("INSERT INTO revisions (persistentStoreIdentifier, revisionNumber, eventId, isEventRevision) VALUES (?, ?, ?, 1)", bindings: [.text(events.storeId), .integer(Int64(number)), .integer(events.merge.id)]) == 1)
        // Control: the upload now takes the save.
        try #require(try store1.fetchEvent(types: [.merge, .save], persistentStoreIdentifier: events.storeId, revisionNumber: number)?.id == events.save.id)
        // In this direction the merge event never had a file.
        for name in cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId) {
            try FileManager.default.removeItem(at: eventsFolder().appendingPathComponent(name))
        }

        for _ in 0..<3 {
            try await stack.syncEnsemble(stack.ensemble1)
            #expect(cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId).isEmpty)
            #expect(cloudEventFiles(withGlobalCount: events.save.globalCount, ofStore: events.storeId).count == 1)
            try await stack.syncEnsemble(stack.ensemble2)
        }

        #expect(try copiesOnDevice2(of: events.save) == 1)
        #expect(try copiesOnDevice2(of: events.merge) == 0)
        stack.context2.refreshAllObjects()
        #expect(stack.fetchParent(named: "onlyOnDevice1", in: stack.context2) != nil)
        #expect(stack.detachErrors.isEmpty)
    }

    // MARK: - The other devices

    /// What a device on 3.0.0 to 3.3.0 puts in the cloud at every sync: the merge event's
    /// content under a name with another global count.
    private func putACopyOfTheFile(of event: StoreModificationEvent, storeId: String, underGlobalCount globalCount: GlobalCount) throws -> String {
        let name = try #require(cloudEventFiles(withGlobalCount: event.globalCount, ofStore: storeId).first)
        let copy = "\(globalCount)_" + name.dropFirst("\(event.globalCount)_".count)
        try FileManager.default.copyItem(at: eventsFolder().appendingPathComponent(name), to: eventsFolder().appendingPathComponent(copy))
        return copy
    }

    @Test("A device does not store an event again that arrives in a file with another name")
    func noSecondCopy() async throws {
        let events = try await device1MergesThenSaves(sameNumber: false)
        try await stack.syncChanges()
        try #require(try copiesOnDevice2(of: events.merge) == 1)
        let eventsOn2 = try stack.ensemble2.eventStore.fetchCompleteEvents().count

        for round in 0..<3 {
            let copy = try putACopyOfTheFile(of: events.merge, storeId: events.storeId, underGlobalCount: 9000 + GlobalCount(round))
            try await stack.syncEnsemble(stack.ensemble2)
            #expect(try copiesOnDevice2(of: events.merge) == 1)
            // The device removes the file, as it removes any file of an event that it does
            // not use.
            #expect(!stack.contentsOfDirectory(atPath: stack.cloudEventsDir()).contains(copy))
        }

        #expect(try stack.ensemble2.eventStore.fetchCompleteEvents().count == eventsOn2)
        #expect(stack.detachErrors.isEmpty)
    }

    /// The check is on the identity of the event. Another event with the same store and the
    /// same revision number is not the same event, and must be stored.
    @Test("A device stores a different event that has the store and the number of an event that it holds")
    func differentEventWithTheSameNumberIsStored() async throws {
        let events = try await device1MergesThenSaves(sameNumber: false)
        try await stack.syncChanges()
        let store2 = stack.ensemble2.eventStore
        let number = try #require(try store2.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: events.storeId)
            .first { $0.uniqueIdentifier == events.merge.uniqueIdentifier }
            .flatMap { try store2.fetchEventRevision(eventId: $0.id)?.revisionNumber })

        // The merge event's file, with another identity: a new unique identifier and another
        // global count. The store and the revision number stay.
        let name = try #require(cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId).first)
        let data = try Data(contentsOf: eventsFolder().appendingPathComponent(name))
        var json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let otherIdentifier = UUID().uuidString
        json["uniqueIdentifier"] = otherIdentifier
        json["globalCount"] = 9000
        let other = "9000_" + name.dropFirst("\(events.merge.globalCount)_".count)
        try JSONSerialization.data(withJSONObject: json).write(to: eventsFolder().appendingPathComponent(other))

        try await stack.syncEnsemble(stack.ensemble2)

        let held = try store2.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: events.storeId)
        let stored = try #require(held.first { $0.uniqueIdentifier == otherIdentifier })
        #expect(try store2.fetchEventRevision(eventId: stored.id)?.revisionNumber == number)
        #expect(try copiesOnDevice2(of: events.merge) == 1)
    }

    /// The case that the check must never get wrong. If any version sends a save under the
    /// number of a merge event that the other devices hold, the save must be stored.
    ///
    /// Stored is not applied. A merge takes the events with numbers above the last one that
    /// it merged, so a device can leave an event with an old number out of its store. That
    /// is for the sender to solve, not for this check.
    @Test("A device stores the save itself when it arrives under the number of a merge event that the device holds")
    func saveWithTheNumberOfAHeldMergeEventIsStored() async throws {
        let events = try await device1MergesThenSaves(sameNumber: false)
        // Device 2 gets the merge event. Then device 1 uploads its save.
        try await stack.syncEnsemble(stack.ensemble2)
        try #require(try copiesOnDevice2(of: events.merge) == 1)
        try await stack.syncEnsemble(stack.ensemble1)
        let mergeNumber = try #require(try stack.ensemble1.eventStore.fetchEventRevision(eventId: events.merge.id)).revisionNumber

        // The save's file, with the merge event's number in the file and in its name.
        let name = try #require(cloudEventFiles(withGlobalCount: events.save.globalCount, ofStore: events.storeId).first)
        let renamed = name.replacingOccurrences(of: "_\(mergeNumber + 1).cdeevent", with: "_\(mergeNumber).cdeevent")
        try #require(renamed != name)
        let url = eventsFolder().appendingPathComponent(name)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var revisions = try #require(json["revisionsByStoreIdentifier"] as? [String: Any])
        try #require(revisions[events.storeId] != nil)
        revisions[events.storeId] = mergeNumber
        json["revisionsByStoreIdentifier"] = revisions
        try JSONSerialization.data(withJSONObject: json).write(to: eventsFolder().appendingPathComponent(renamed))
        try FileManager.default.removeItem(at: url)

        try await stack.syncEnsemble(stack.ensemble2)

        let store2 = stack.ensemble2.eventStore
        let held = try store2.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: events.storeId)
        let stored = try #require(held.first { $0.uniqueIdentifier == events.save.uniqueIdentifier })
        #expect(stored.type == .save)
        #expect(stored.globalCount == events.save.globalCount)
        #expect(try store2.fetchEventRevision(eventId: stored.id)?.revisionNumber == mergeNumber)
        #expect(try store2.fetchObjectChangeCount(eventId: stored.id) == 1)
        #expect(try copiesOnDevice2(of: events.merge) == 1)
    }

    /// The merge event's file of device 1, in the cloud, after device 2 has stored the event.
    private func fileOfTheMergeEventThatDevice2Holds() async throws -> URL {
        let events = try await device1MergesThenSaves(sameNumber: false)
        try await stack.syncEnsemble(stack.ensemble2)
        try #require(try copiesOnDevice2(of: events.merge) == 1)
        let name = try #require(cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId).first)
        return eventsFolder().appendingPathComponent(name)
    }

    @Test("The import skips only the same event: one that differs in its identifier only, its global count only, its revision number only or its store only is stored", arguments: ["uniqueIdentifier", "globalCount", "revisionNumber", "storeIdentifier"])
    func importSkipsOnlyTheSameEvent(differsIn key: String) async throws {
        let original = try await fileOfTheMergeEventThatDevice2Holds()
        let store2 = stack.ensemble2.eventStore
        let before = try store2.fetchCompleteEvents().count

        // Control: the same file again is skipped, with no error.
        let same = JSONEventImport(eventStore: store2, importURLs: [original])
        try same.run()
        #expect(same.eventWasAlreadyHeld)
        #expect(same.eventId == nil)
        #expect(try store2.fetchCompleteEvents().count == before)

        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: original)) as? [String: Any])
        let storeId = try #require(json["storeIdentifier"] as? String)
        var revisions = try #require(json["revisionsByStoreIdentifier"] as? [String: Any])
        let number = try #require(revisions[storeId] as? NSNumber)
        try #require(json["uniqueIdentifier"] is String && json["globalCount"] is NSNumber)
        switch key {
        case "uniqueIdentifier": json[key] = UUID().uuidString
        case "globalCount": json[key] = 9000
        case "revisionNumber": revisions[storeId] = number.intValue + 100
        default:
            let otherStore = UUID().uuidString
            revisions[storeId] = nil
            revisions[otherStore] = number
            json["storeIdentifier"] = otherStore
        }
        json["revisionsByStoreIdentifier"] = revisions
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString + ".cdeevent")
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let other = JSONEventImport(eventStore: store2, importURLs: [file])
        try other.run()
        #expect(!other.eventWasAlreadyHeld)
        #expect(other.eventId != nil)
        #expect(try store2.fetchCompleteEvents().count == before + 1)

        // The same importer again: now the event is held. The identifier of the first run
        // must not stay.
        try other.run()
        #expect(other.eventWasAlreadyHeld)
        #expect(other.eventId == nil)
        #expect(try store2.fetchCompleteEvents().count == before + 1)
    }

    /// Baselines of different devices can share an identifier, and a baseline that arrives
    /// again must go through the usual checks of a baseline.
    @Test("The import never skips a baseline")
    func baselineIsNeverSkipped() async throws {
        _ = try await device1MergesThenSaves(sameNumber: false)
        let name = try #require(stack.contentsOfDirectory(atPath: stack.cloudBaselinesDir()).first)
        let file = URL(fileURLWithPath: stack.cloudBaselinesDir()).appendingPathComponent(name)
        let store2 = stack.ensemble2.eventStore
        let database = try #require(store2.database)
        func baselineRows() throws -> Int64 {
            try database.queryScalar("SELECT COUNT(*) FROM events WHERE type IN (?, ?)", bindings: [.integer(Int64(StoreModificationEventType.baseline.rawValue)), .integer(Int64(StoreModificationEventType.baselineMissingDependencies.rawValue))]) ?? 0
        }

        // Device 2 can hold this baseline already, as a usable one.
        let first = JSONEventImport(eventStore: store2, importURLs: [file])
        try first.run()
        #expect(!first.eventWasAlreadyHeld)
        let firstId = try #require(first.eventId)
        // An imported baseline waits for its check. Make it a usable baseline, so that the
        // file surely names a row with the same identifier, global count, type, store and
        // number.
        try #require(try database.execute("UPDATE events SET type = ? WHERE id = ?", bindings: [.integer(Int64(StoreModificationEventType.baseline.rawValue)), .integer(firstId)]) == 1)
        let before = try baselineRows()

        let second = JSONEventImport(eventStore: store2, importURLs: [file])
        try second.run()

        #expect(!second.eventWasAlreadyHeld)
        #expect(second.eventId != nil)
        #expect(second.eventId != firstId)
        #expect(try baselineRows() == before + 1)
    }

    /// A row of an import that a kill cut off is marked incomplete, and is swept at the next
    /// launch. It is not the event: the event's file must be imported again.
    @Test("The import stores an event when this event store holds only an incomplete row of it")
    func incompleteRowIsNotTheEvent() async throws {
        let events = try await device1MergesThenSaves(sameNumber: false)
        try await stack.syncEnsemble(stack.ensemble2)
        let store2 = stack.ensemble2.eventStore
        let held = try #require(try store2.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: events.storeId).first { $0.uniqueIdentifier == events.merge.uniqueIdentifier })
        let name = try #require(cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId).first)
        let database = try #require(store2.database)
        try #require(try database.execute("UPDATE events SET type = ? WHERE id = ?", bindings: [.integer(Int64(StoreModificationEventType.incomplete.rawValue)), .integer(held.id)]) == 1)
        let before = try store2.fetchCompleteEvents().count

        let importer = JSONEventImport(eventStore: store2, importURLs: [eventsFolder().appendingPathComponent(name)])
        try importer.run()

        #expect(!importer.eventWasAlreadyHeld)
        #expect(importer.eventId != nil)
        #expect(try store2.fetchCompleteEvents().count == before + 1)
    }

    @Test("An import that skipped an event still reports a file that is no event")
    func skipDoesNotHideAFileThatIsNoEvent() async throws {
        let original = try await fileOfTheMergeEventThatDevice2Holds()
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString + ".cdeevent")
        try FileManager.default.copyItem(at: original, to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let importer = JSONEventImport(eventStore: stack.ensemble2.eventStore, importURLs: [file])
        try importer.run()
        try #require(importer.eventWasAlreadyHeld)

        try Data("[]".utf8).write(to: file)
        #expect(throws: (any Error).self) { try importer.run() }
        #expect(!importer.eventWasAlreadyHeld)
    }

    /// A new device, or one that was away: the event and its copy under another name are in
    /// the cloud at the same time, and the device imports them in no fixed order.
    @Test("A device that downloads an event and a copy of it under another name in one sync stores the event once")
    func eventAndItsCopyInOneDownload() async throws {
        let events = try await device1MergesThenSaves(sameNumber: false)
        // Control: device 2 has not fetched the merge event of device 1 yet.
        try #require(try copiesOnDevice2(of: events.merge) == 0)
        let copy = try putACopyOfTheFile(of: events.merge, storeId: events.storeId, underGlobalCount: 9000)

        try await stack.syncEnsemble(stack.ensemble2)

        #expect(try copiesOnDevice2(of: events.merge) == 1)
        #expect(!stack.contentsOfDirectory(atPath: stack.cloudEventsDir()).contains(copy))
        #expect(cloudEventFiles(withGlobalCount: events.merge.globalCount, ofStore: events.storeId).count == 1)
        #expect(stack.detachErrors.isEmpty)
    }

    // MARK: - Both together

    @Test("With the two events on one device, the other device's event store does not grow")
    func noLoop() async throws {
        let events = try await device1MergesThenSaves(sameNumber: true)
        try await stack.syncChanges()
        let eventsOn2 = try stack.ensemble2.eventStore.fetchCompleteEvents().count
        let files = stack.contentsOfDirectory(atPath: stack.cloudEventsDir()).sorted()

        for _ in 0..<4 { try await stack.syncChanges() }

        #expect(try stack.ensemble2.eventStore.fetchCompleteEvents().count == eventsOn2)
        #expect(stack.contentsOfDirectory(atPath: stack.cloudEventsDir()).sorted() == files)
        #expect(try copiesOnDevice2(of: events.merge) == 1)
    }
}

}
