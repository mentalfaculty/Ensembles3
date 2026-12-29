import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// A save is captured in three steps: a mark in the metadata file, the event in one
/// transaction, the mark removed. A kill between the last two leaves a mark for a save
/// whose event is complete. The next launch must not detach for it.
extension SyncTests {
@Suite("FinishedCaptureAtLaunch", .serialized) @MainActor struct FinishedCaptureAtLaunchTests {

    /// Two devices that share one parent "a" with value 1.
    func start() async throws -> SyncTestStack {
        let stack = SyncTestStack()
        stack.insertParent(name: "a", in: stack.context1).setValue(1.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChanges()
        return stack
    }

    /// Device 1 saves an edit that is not sent. Returns the identifier of its save event.
    func saveUnsentEdit(_ stack: SyncTestStack) async throws -> String {
        stack.fetchParent(named: "a", in: stack.context1)!.setValue(2.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await stack.ensemble1.processPendingChanges()
        let storeId = try #require(stack.ensemble1.eventStore.persistentStoreIdentifier)
        let saves = try stack.ensemble1.eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: storeId)
        return try #require(saves.max { $0.globalCount < $1.globalCount }).uniqueIdentifier
    }

    /// Stops device 1 and writes marks into its metadata file, as a killed capture leaves
    /// them. Returns the number of files changed, which must be 1.
    func stopDevice1(_ stack: SyncTestStack, leavingMarks marks: [String]) -> Int {
        stack.ensemble1.dismantle()
        var changed = 0
        for case let path as String in FileManager.default.enumerator(atPath: stack.eventDataRoot1)! where path.hasSuffix("store-metadata.plist") {
            let file = (stack.eventDataRoot1 as NSString).appendingPathComponent(path)
            guard let metadata = NSMutableDictionary(contentsOfFile: file) else { continue }
            metadata["incompleteMandatoryEventIdentifiers"] = marks
            if metadata.write(toFile: file, atomically: true) { changed += 1 }
        }
        #expect(Set(marksOnDisk(stack)) == Set(marks), "the marks did not reach the metadata file")
        return changed
    }

    private func metadataFiles(_ stack: SyncTestStack) -> [String] {
        var files: [String] = []
        for case let path as String in FileManager.default.enumerator(atPath: stack.eventDataRoot1)! where path.hasSuffix("store-metadata.plist") {
            files.append((stack.eventDataRoot1 as NSString).appendingPathComponent(path))
        }
        return files
    }

    /// The marks in device 1's metadata file, read from the disk.
    func marksOnDisk(_ stack: SyncTestStack) -> [String] {
        var marks: [String] = []
        for case let path as String in FileManager.default.enumerator(atPath: stack.eventDataRoot1)! where path.hasSuffix("store-metadata.plist") {
            let file = (stack.eventDataRoot1 as NSString).appendingPathComponent(path)
            marks += NSDictionary(contentsOfFile: file)?["incompleteMandatoryEventIdentifiers"] as? [String] ?? []
        }
        return marks
    }

    /// Launches device 1 again and waits until its launch checks are done: the mark is
    /// removed, or the ensemble has detached.
    func launchDevice1(_ stack: SyncTestStack) async throws -> CoreDataEnsemble {
        let ensemble = try #require(stack.reopenEnsemble1())
        for _ in 0..<200 where ensemble.isAttached && !ensemble.eventStore.incompleteMandatoryEventIdentifiers.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        // A detach by the launch check empties the marks before it ends. It runs on the
        // operation queue, and so does this call, which therefore returns after it.
        _ = try? await ensemble.rebaseMetrics()
        return ensemble
    }

    func value(of name: String, _ stack: SyncTestStack, _ context: NSManagedObjectContext) -> Double? {
        context.performAndWait { context.refreshAllObjects() }
        return (stack.fetchParent(named: name, in: context)?.value(forKey: "doubleProperty") as? NSNumber)?.doubleValue
    }

    @Test("A mark whose save event is complete does not detach, and the unsent edit reaches the other device")
    func completeEventStaysAttached() async throws {
        let stack = try await start()
        let token = try await saveUnsentEdit(stack)
        #expect(stopDevice1(stack, leavingMarks: [token]) == 1)

        let ensemble = try await launchDevice1(stack)

        #expect(ensemble.isAttached)
        #expect(stack.detachErrors.isEmpty)
        #expect(ensemble.eventStore.incompleteMandatoryEventIdentifiers.isEmpty)
        #expect(marksOnDisk(stack).isEmpty)

        try await ensemble.sync()
        try await stack.ensemble2.sync()
        #expect(value(of: "a", stack, stack.context2) == 2.0)
        #expect(value(of: "a", stack, stack.context1) == 2.0)
    }

    @Test("After the mark is removed, the launch after that is a normal one")
    func laterLaunchIsNormal() async throws {
        let stack = try await start()
        let token = try await saveUnsentEdit(stack)
        #expect(stopDevice1(stack, leavingMarks: [token]) == 1)
        _ = try await launchDevice1(stack)

        let ensemble = try await launchDevice1(stack)

        #expect(ensemble.isAttached)
        #expect(stack.detachErrors.isEmpty)
        #expect(marksOnDisk(stack).isEmpty)
    }

    @Test("A mark with no event still detaches with 203")
    func missingEventDetaches() async throws {
        let stack = try await start()
        _ = try await saveUnsentEdit(stack)
        #expect(stopDevice1(stack, leavingMarks: ["no-such-event"]) == 1)

        let ensemble = try await launchDevice1(stack)

        #expect(!ensemble.isAttached)
        #expect(stack.detachErrors.count == 1)
        #expect(stack.detachErrors.first as? EnsembleError == .dataCorruptionDetected)
    }

    @Test("A mark whose event was not finished still detaches")
    func unfinishedEventDetaches() async throws {
        let stack = try await start()
        _ = try await saveUnsentEdit(stack)
        // An event row that never got its real type, as a capture leaves it before its last step.
        let builder = EventBuilder(eventStore: stack.ensemble1.eventStore)
        builder.makeNewEvent(ofType: .save, uniqueIdentifier: "half-written")
        try stack.ensemble1.eventStore.flush()
        #expect(try stack.ensemble1.eventStore.fetchEvent(uniqueIdentifier: "half-written")?.type == .incomplete)
        #expect(stopDevice1(stack, leavingMarks: ["half-written"]) == 1)

        let ensemble = try await launchDevice1(stack)

        #expect(!ensemble.isAttached)
        #expect(stack.detachErrors.first as? EnsembleError == .dataCorruptionDetected)
    }

    @Test("One complete and one missing event still detach")
    func oneMissingAmongTwoDetaches() async throws {
        let stack = try await start()
        let token = try await saveUnsentEdit(stack)
        #expect(stopDevice1(stack, leavingMarks: [token, "no-such-event"]) == 1)

        let ensemble = try await launchDevice1(stack)

        #expect(!ensemble.isAttached)
        #expect(stack.detachErrors.count == 1)
        #expect(stack.detachErrors.first as? EnsembleError == .dataCorruptionDetected)
    }

    @Test("A mark that names another kind of event still detaches")
    func markOfAnotherEventTypeDetaches() async throws {
        let stack = try await start()
        _ = try await saveUnsentEdit(stack)
        let baseline = try #require(try stack.ensemble1.eventStore.fetchBaselineEvent())
        #expect(stopDevice1(stack, leavingMarks: [baseline.uniqueIdentifier]) == 1)

        let ensemble = try await launchDevice1(stack)

        #expect(!ensemble.isAttached)
        #expect(stack.detachErrors.first as? EnsembleError == .dataCorruptionDetected)
    }

    @Test("Two marks whose save events are both complete do not detach")
    func twoCompleteEventsStayAttached() async throws {
        let stack = try await start()
        let first = try await saveUnsentEdit(stack)
        stack.insertParent(name: "b", in: stack.context1).setValue(3.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await stack.ensemble1.processPendingChanges()
        let storeId = try #require(stack.ensemble1.eventStore.persistentStoreIdentifier)
        let saves = try stack.ensemble1.eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: storeId)
        let second = try #require(saves.max { $0.globalCount < $1.globalCount }).uniqueIdentifier
        #expect(first != second)
        #expect(stopDevice1(stack, leavingMarks: [first, second]) == 1)

        let ensemble = try await launchDevice1(stack)

        #expect(ensemble.isAttached)
        #expect(stack.detachErrors.isEmpty)
        #expect(marksOnDisk(stack).isEmpty)
        try await ensemble.sync()
        try await stack.ensemble2.sync()
        #expect(value(of: "a", stack, stack.context2) == 2.0)
        #expect(value(of: "b", stack, stack.context2) == 3.0)
    }

    @Test("A save after the repaired launch reaches the other device")
    func saveAfterTheRepairedLaunchSyncs() async throws {
        let stack = try await start()
        let token = try await saveUnsentEdit(stack)
        #expect(stopDevice1(stack, leavingMarks: [token]) == 1)
        let ensemble = try await launchDevice1(stack)
        #expect(ensemble.isAttached)

        stack.context1.performAndWait { stack.context1.refreshAllObjects() }
        stack.fetchParent(named: "a", in: stack.context1)!.setValue(4.0, forKey: "doubleProperty")
        stack.insertParent(name: "c", in: stack.context1).setValue(5.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await ensemble.sync()
        try await stack.ensemble2.sync()

        #expect(value(of: "a", stack, stack.context2) == 4.0)
        #expect(value(of: "c", stack, stack.context2) == 5.0)
        #expect(stack.fetchParents(in: stack.context2).count == 2)
        #expect(stack.detachErrors.isEmpty)
    }

    /// The other tests write the mark themselves, from the event's identifier. This one
    /// takes the metadata file as a real capture leaves it between its last two steps.
    @Test("The metadata file of a real capture, taken after the event and before the mark's removal, does not detach")
    func realCaptureStateStaysAttached() async throws {
        let stack = try await start()
        let files = metadataFiles(stack)
        #expect(files.count == 1)
        let file = try #require(files.first)

        // The hook runs before each write of the metadata file. Before the write that
        // removes the mark, the file still has the mark and the event is committed.
        nonisolated(unsafe) var fileWithMark: Data?
        let eventStore = stack.ensemble1.eventStore
        eventStore.beforeStoreMetadataWriteForTesting = {
            let marks = NSDictionary(contentsOfFile: file)?["incompleteMandatoryEventIdentifiers"] as? [String] ?? []
            if !marks.isEmpty { fileWithMark = FileManager.default.contents(atPath: file) }
        }
        let token = try await saveUnsentEdit(stack)
        eventStore.beforeStoreMetadataWriteForTesting = nil

        stack.ensemble1.dismantle()
        let data = try #require(fileWithMark, "no metadata write of the capture had a mark on the disk")
        try data.write(to: URL(fileURLWithPath: file), options: .atomic)
        #expect(marksOnDisk(stack) == [token], "the mark of a capture is not the identifier of its event")

        let ensemble = try await launchDevice1(stack)

        #expect(ensemble.isAttached)
        #expect(stack.detachErrors.isEmpty)
        #expect(marksOnDisk(stack).isEmpty)
        try await ensemble.sync()
        try await stack.ensemble2.sync()
        #expect(value(of: "a", stack, stack.context2) == 2.0)
    }
}
}
