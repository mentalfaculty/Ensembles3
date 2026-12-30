import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {

/// A merge gives its event the store's next revision number while the event is still
/// incomplete, and a save that the app makes during the merge takes the same number: the
/// merge must then give way (it fails with `saveOccurredDuringMerge` and runs again). When
/// it does not, the store has two complete events with one revision number, and one of
/// them never reaches the other devices. Found by the random runs of the Speeches app
/// (2026-12-29): a deleted card stayed on the other device for good, with no error.
@Suite("MergeEventRevision", .serialized)
@MainActor
struct MergeEventRevisionTests {
    let stack = SyncTestStack()

    /// Makes one save on device 1's store, from a context of its own, the first time it is
    /// asked. Not main-actor: the merge calls it on its own task.
    private final class LateSave: @unchecked Sendable {
        private let context: NSManagedObjectContext
        private let name: String
        private let lock = NSLock()
        private var count = 0

        init(coordinator: NSPersistentStoreCoordinator, name: String) {
            let context = NSManagedObjectContext(.privateQueue)
            context.persistentStoreCoordinator = coordinator
            self.context = context
            self.name = name
        }

        /// How often the merge asked.
        var calls: Int { lock.withLock { count } }

        func hook() -> @Sendable () -> Void {
            { [self] in
                let isFirst = lock.withLock { () -> Bool in
                    count += 1
                    return count == 1
                }
                guard isFirst else { return }
                context.performAndWait {
                    let parent = NSEntityDescription.insertNewObject(forEntityName: "Parent", into: context)
                    parent.setValue(name, forKey: "name")
                    try! context.save()
                }
            }
        }
    }

    /// A save on device 1's store from a context and a thread of its own. A test can hold it
    /// just before the save monitor records it, and just after (before any later observer of
    /// the save runs). Not main-actor: the merge and the saving thread call it.
    private final class HeldSave: @unchecked Sendable {
        private let context: NSManagedObjectContext
        private let name: String
        private let holdsBeforeRecording: Bool
        private let holdsAfterRecording: Bool
        private let reachedRecording = DispatchSemaphore(value: 0)
        private let releaseBeforeRecording = DispatchSemaphore(value: 0)
        private let recorded = DispatchSemaphore(value: 0)
        private let releaseAfterRecording = DispatchSemaphore(value: 0)
        private let finished = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var hookCalls = 0
        private var wasRecordedInsideHook = false
        private var didReachRecordingInsideHook = false
        private var observers: [NSObjectProtocol] = []

        init(coordinator: NSPersistentStoreCoordinator, name: String, holdsBeforeRecording: Bool = false, holdsAfterRecording: Bool = false) {
            let context = NSManagedObjectContext(.privateQueue)
            context.persistentStoreCoordinator = coordinator
            self.context = context
            self.name = name
            self.holdsBeforeRecording = holdsBeforeRecording
            self.holdsAfterRecording = holdsAfterRecording
            let center = NotificationCenter.default
            observers.append(center.addObserver(forName: .monitoredManagedObjectContextSaveChangesWillBeStored, object: context, queue: nil) { [self] _ in
                reachedRecording.signal()
                if self.holdsBeforeRecording { releaseBeforeRecording.wait() }
            })
            observers.append(center.addObserver(forName: .monitoredManagedObjectContextSaveChangesWereStored, object: context, queue: nil) { [self] _ in
                recorded.signal()
                if self.holdsAfterRecording { releaseAfterRecording.wait() }
            })
        }

        /// Removes the observers (their blocks hold this object) and lets a held save go on.
        /// Call it at the end of every test, also a failed one.
        func finish() {
            let toRemove = lock.withLock { () -> [NSObjectProtocol] in
                defer { observers = [] }
                return observers
            }
            toRemove.forEach { NotificationCenter.default.removeObserver($0) }
            releaseBeforeRecording.signal()
            releaseAfterRecording.signal()
        }

        var calls: Int { lock.withLock { hookCalls } }
        var recordedInsideHook: Bool { lock.withLock { wasRecordedInsideHook } }
        /// True when the save was at the point of recording while the hook still waited.
        var reachedRecordingInsideHook: Bool { lock.withLock { didReachRecordingInsideHook } }

        /// Starts the save on the context's own queue and returns at once.
        func start() {
            context.perform { [self] in
                let parent = NSEntityDescription.insertNewObject(forEntityName: "Parent", into: context)
                parent.setValue(name, forKey: "name")
                try! context.save()
                finished.signal()
            }
        }

        func waitUntilItReachesRecording(seconds: Double) -> Bool { reachedRecording.wait(timeout: .now() + seconds) == .success }
        func waitUntilFinished(seconds: Double) -> Bool { finished.wait(timeout: .now() + seconds) == .success }
        func releaseAfterRecordingHold() { releaseAfterRecording.signal() }

        /// For `willCompleteMergeEventForTesting`. The first time, lets the held save be
        /// recorded and waits for that; the save then stays held, so no later observer of it
        /// has run when the merge goes on.
        func hookThatLetsTheSaveBeRecorded() -> @Sendable () -> Void {
            { [self] in
                let isFirst = lock.withLock { () -> Bool in
                    hookCalls += 1
                    return hookCalls == 1
                }
                guard isFirst else { return }
                releaseBeforeRecording.signal()
                let wasRecorded = recorded.wait(timeout: .now() + 20) == .success
                lock.withLock { wasRecordedInsideHook = wasRecorded }
            }
        }

        /// For `isCompletingMergeEventForTesting`. The first time, starts the save, waits until
        /// it is at the point of recording (up to 20 s, for a busy Mac), and only then gives it
        /// `seconds` to be recorded.
        func hookThatStartsTheSave(andWaits seconds: Double) -> @Sendable () -> Void {
            { [self] in
                let isFirst = lock.withLock { () -> Bool in
                    hookCalls += 1
                    return hookCalls == 1
                }
                guard isFirst else { return }
                start()
                let didReach = reachedRecording.wait(timeout: .now() + 20) == .success
                let wasRecorded = recorded.wait(timeout: .now() + seconds) == .success
                lock.withLock {
                    didReachRecordingInsideHook = didReach
                    wasRecordedInsideHook = wasRecorded
                }
            }
        }
    }

    /// Deletes the incomplete events of a store's own history, the first time it is asked.
    /// Not main-actor: the merge calls it on its own task.
    private final class EventRemover: @unchecked Sendable {
        private let eventStore: EventStore
        private let lock = NSLock()
        private var count = 0
        private var removedCount = 0

        init(eventStore: EventStore) {
            self.eventStore = eventStore
        }

        var calls: Int { lock.withLock { count } }
        var removed: Int { lock.withLock { removedCount } }

        func hook() -> @Sendable () -> Void {
            { [self] in
                let isFirst = lock.withLock { () -> Bool in
                    count += 1
                    return count == 1
                }
                guard isFirst else { return }
                let events = (try? eventStore.fetchEvents(types: [.incomplete], persistentStoreIdentifier: eventStore.persistentStoreIdentifier)) ?? []
                for event in events { try? eventStore.deleteEvent(id: event.id) }
                lock.withLock { removedCount = events.count }
            }
        }
    }

    /// Reads the newest event of an event store from a second connection after each write
    /// statement of the first one, from the moment it is told to start. Not main-actor: the
    /// merge's task calls it.
    private final class Onlooker: @unchecked Sendable {
        private let database: SQLiteDatabase
        private let lock = NSLock()
        private var isWatching = false
        private var rowBefore: [[SQLiteValue]] = []
        private var rowsSeen: [[[SQLiteValue]]] = []

        init(path: String) throws {
            database = try SQLiteDatabase(path: path)
        }

        private func newestEvent() -> [[SQLiteValue]] {
            (try? database.query("SELECT type, globalCount FROM events ORDER BY id DESC LIMIT 1")) ?? []
        }

        /// Call before the first write: keeps what the newest event is now.
        func start() {
            let row = newestEvent()
            lock.withLock {
                rowBefore = row
                isWatching = true
            }
        }

        /// Call after each statement of the first connection.
        func look() {
            guard lock.withLock({ isWatching }) else { return }
            let row = newestEvent()
            lock.withLock { rowsSeen.append(row) }
        }

        func stop() {
            lock.withLock { isWatching = false }
            database.close()
        }

        /// For `afterStatementForTesting`. Made here, not in a main-actor test: the merge's
        /// task calls it.
        func lookHook() -> () -> Void {
            { [self] in look() }
        }

        /// For `isCompletingMergeEventForTesting`.
        func startHook() -> @Sendable () -> Void {
            { [self] in start() }
        }

        var before: [[SQLiteValue]] { lock.withLock { rowBefore } }
        var seen: [[[SQLiteValue]]] { lock.withLock { rowsSeen } }
    }

    /// The revision numbers of the store's own save and merge events that more than one
    /// complete event has.
    private func repeatedOwnRevisions(of eventStore: EventStore) throws -> [RevisionNumber] {
        let storeId = try #require(eventStore.persistentStoreIdentifier)
        let events = try eventStore.fetchEvents(types: [.save, .merge], persistentStoreIdentifier: storeId)
        var counts: [RevisionNumber: Int] = [:]
        for event in events {
            let revision = try #require(try eventStore.fetchEventRevision(eventId: event.id))
            counts[revision.revisionNumber, default: 0] += 1
        }
        return counts.filter { $0.value > 1 }.keys.sorted()
    }

    /// Device 2's object reaches the cloud, so device 1's next sync has something to merge.
    private func prepareAMergeForDevice1() async throws {
        try await stack.attachStores()
        try await stack.syncChanges()
        stack.insertParent(name: "fromDevice2", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsemble(stack.ensemble2)
    }

    // The two tests below are the whole path as an app meets it: a save just before the
    // completion. The merge gives way to it by the save flag or by the count, whichever sees
    // it. Each half of the fix alone is proved by the tests after them: the count by "a save
    // that it was not told of", the one transaction by "a save on another thread" and "a
    // second connection".

    @Test("A save that lands just before a merge event is completed does not share its revision number")
    func lateSaveGetsItsOwnRevision() async throws {
        try await prepareAMergeForDevice1()
        let coordinator = try #require(stack.context1.persistentStoreCoordinator)
        let lateSave = LateSave(coordinator: coordinator, name: "savedAsTheMergeEnds")
        stack.ensemble1.willCompleteMergeEventForTesting = lateSave.hook()

        try await stack.syncEnsemble(stack.ensemble1)

        // Control: the merge ran and asked, and the save is in the store and in an event.
        #expect(lateSave.calls >= 1)
        let eventStore = stack.ensemble1.eventStore
        let storeId = try #require(eventStore.persistentStoreIdentifier)
        let saves = try eventStore.fetchEvents(types: [.save], persistentStoreIdentifier: storeId)
        #expect(!saves.isEmpty)

        #expect(try repeatedOwnRevisions(of: eventStore) == [])
    }

    @Test("A save that lands just before a merge event is completed reaches the other device")
    func lateSaveReachesTheOtherDevice() async throws {
        try await prepareAMergeForDevice1()
        let coordinator = try #require(stack.context1.persistentStoreCoordinator)
        let lateSave = LateSave(coordinator: coordinator, name: "savedAsTheMergeEnds")
        stack.ensemble1.willCompleteMergeEventForTesting = lateSave.hook()

        try await stack.syncEnsemble(stack.ensemble1)
        #expect(lateSave.calls >= 1)
        stack.ensemble1.willCompleteMergeEventForTesting = nil

        try await stack.syncChanges()
        try await stack.syncChanges()

        stack.context1.performAndWait { stack.context1.refreshAllObjects() }
        #expect(stack.fetchParent(named: "savedAsTheMergeEnds", in: stack.context1) != nil)
        #expect(stack.fetchParent(named: "fromDevice2", in: stack.context1) != nil)
        #expect(stack.fetchParent(named: "savedAsTheMergeEnds", in: stack.context2) != nil)
        #expect(stack.fetchParent(named: "fromDevice2", in: stack.context2) != nil)
    }

    /// The save began before the merge, so the merge was not told of it, and the save monitor
    /// records it while the merge's event is incomplete: it takes the merge event's number.
    /// Only the count of events with that number shows this to the merge.
    @Test("A merge runs again when a save that it was not told of took its event's revision number")
    func mergeGivesWayToASaveItDidNotSee() async throws {
        try await prepareAMergeForDevice1()
        let coordinator = try #require(stack.context1.persistentStoreCoordinator)
        let save = HeldSave(coordinator: coordinator, name: "recordedDuringTheMerge", holdsBeforeRecording: true, holdsAfterRecording: true)
        defer { save.finish() }
        save.start()
        try #require(save.waitUntilItReachesRecording(seconds: 20))
        stack.ensemble1.willCompleteMergeEventForTesting = save.hookThatLetsTheSaveBeRecorded()

        try await stack.syncEnsemble(stack.ensemble1)
        save.releaseAfterRecordingHold()
        try #require(save.waitUntilFinished(seconds: 20))
        stack.ensemble1.willCompleteMergeEventForTesting = nil

        // Control: the save was recorded while the first attempt of the merge waited.
        #expect(save.recordedInsideHook)
        // The first attempt gave way, and the second one completed.
        #expect(save.calls == 2)
        #expect(try repeatedOwnRevisions(of: stack.ensemble1.eventStore) == [])

        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(stack.fetchParent(named: "recordedDuringTheMerge", in: stack.context2) != nil)
        #expect(stack.fetchParent(named: "fromDevice2", in: stack.context1) != nil)
    }

    /// The check and the completion of the merge event are one transaction, and the save
    /// monitor records a save in a transaction too, so the save waits.
    @Test("A save on another thread is not recorded between a merge's check and the completion of its event")
    func saveWaitsForTheCompletionOfTheMergeEvent() async throws {
        try await prepareAMergeForDevice1()
        let coordinator = try #require(stack.context1.persistentStoreCoordinator)
        let save = HeldSave(coordinator: coordinator, name: "savedDuringTheCompletion")
        defer { save.finish() }
        stack.ensemble1.isCompletingMergeEventForTesting = save.hookThatStartsTheSave(andWaits: 1.5)

        try await stack.syncEnsemble(stack.ensemble1)
        try #require(save.waitUntilFinished(seconds: 20))
        stack.ensemble1.isCompletingMergeEventForTesting = nil

        #expect(save.calls == 1)
        // Control: the save was at its recording while the merge was between its check and
        // the completion. Without this, "not recorded" could mean "too slow to get there".
        #expect(save.reachedRecordingInsideHook)
        #expect(!save.recordedInsideHook)
        #expect(try repeatedOwnRevisions(of: stack.ensemble1.eventStore) == [])

        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(stack.fetchParent(named: "savedDuringTheCompletion", in: stack.context2) != nil)
        #expect(stack.fetchParent(named: "fromDevice2", in: stack.context1) != nil)
    }

    /// The completion writes the event's global count and then its type. A kill between the
    /// two must leave the event as it was (incomplete, swept at the next launch), not with
    /// half of the completion.
    @Test("A second connection never sees half of the completion of a merge event")
    func completionOfTheMergeEventIsAllOrNothing() async throws {
        try await prepareAMergeForDevice1()
        let eventStore = stack.ensemble1.eventStore
        let path = (eventStore.pathToEventStoreRootDirectory as NSString).appendingPathComponent("eventstore.db")
        let onlooker = try Onlooker(path: path)
        let database = try #require(eventStore.database)
        database.afterStatementForTesting = onlooker.lookHook()
        stack.ensemble1.isCompletingMergeEventForTesting = onlooker.startHook()

        try await stack.syncEnsemble(stack.ensemble1)
        database.afterStatementForTesting = nil
        stack.ensemble1.isCompletingMergeEventForTesting = nil
        onlooker.stop()

        // Control: the newest event at the start was the merge's own, not yet complete.
        let before = onlooker.before
        let incomplete = SQLiteValue.integer(Int64(StoreModificationEventType.incomplete.rawValue))
        let merge = SQLiteValue.integer(Int64(StoreModificationEventType.merge.rawValue))
        #expect(before.first?.first == incomplete)

        // After the first write (the count) and after the second (the type) the second
        // connection still sees the event as it was; after the commit it sees it complete.
        let seen = onlooker.seen
        try #require(seen.count >= 3)
        #expect(seen[0] == before)
        #expect(seen[1] == before)
        #expect(seen[2].first?.first == merge)
        #expect(seen[2] != before)
    }

    /// An incomplete event can stay behind with the store's next revision number (an event
    /// that could not be completed or deleted; the next launch sweeps it). It does not count
    /// for the last revision, so the next merge takes the same number. The merge must not give
    /// way to it: it would do so at every sync, until the next launch or the next recorded save.
    @Test("A leftover incomplete event with the next revision number does not stop a merge")
    func leftoverIncompleteEventDoesNotStopAMerge() async throws {
        try await prepareAMergeForDevice1()
        let eventStore = stack.ensemble1.eventStore
        let storeId = try #require(eventStore.persistentStoreIdentifier)
        let leftover = EventBuilder(eventStore: eventStore)
        let leftoverRevision = try #require(leftover.makeNewEvent(ofType: .merge))
        #expect(try eventStore.fetchEvents(types: [.incomplete], persistentStoreIdentifier: storeId).count == 1)

        try await stack.syncEnsemble(stack.ensemble1)

        // Control: the merge took the leftover's number.
        let merges = try eventStore.fetchEvents(types: [.merge], persistentStoreIdentifier: storeId)
        let mergeRevisions = try merges.map { try #require(try eventStore.fetchEventRevision(eventId: $0.id)).revisionNumber }
        #expect(mergeRevisions.contains(leftoverRevision.revisionNumber))
        #expect(stack.fetchParent(named: "fromDevice2", in: stack.context1) != nil)
        #expect(try repeatedOwnRevisions(of: eventStore) == [])
    }

    /// With no event of its own left, a merge has nothing to complete. It must not report a
    /// merge that has no event: it gives way and runs again.
    @Test("A merge whose own event is gone runs again")
    func mergeWhoseEventIsGoneRunsAgain() async throws {
        try await prepareAMergeForDevice1()
        let eventStore = stack.ensemble1.eventStore
        let storeId = try #require(eventStore.persistentStoreIdentifier)
        let mergesBefore = try eventStore.fetchEvents(types: [.merge], persistentStoreIdentifier: storeId).count
        let remover = EventRemover(eventStore: eventStore)
        stack.ensemble1.willCompleteMergeEventForTesting = remover.hook()

        try await stack.syncEnsemble(stack.ensemble1)
        stack.ensemble1.willCompleteMergeEventForTesting = nil

        // Control: the first attempt lost its event.
        #expect(remover.removed == 1)
        // The first attempt gave way, and the second one completed with an event.
        #expect(remover.calls == 2)
        #expect(try eventStore.fetchEvents(types: [.merge], persistentStoreIdentifier: storeId).count == mergesBefore + 1)
        #expect(stack.fetchParent(named: "fromDevice2", in: stack.context1) != nil)
    }

    @Test("Control: with no save at the end of a merge, no revision number is used twice")
    func noLateSaveNoRepeatedRevision() async throws {
        try await prepareAMergeForDevice1()
        try await stack.syncEnsemble(stack.ensemble1)
        stack.insertParent(name: "savedAfterTheMerge", in: stack.context1)
        stack.save(stack.context1)
        try await stack.syncChanges()

        #expect(try repeatedOwnRevisions(of: stack.ensemble1.eventStore) == [])
        #expect(stack.fetchParent(named: "savedAfterTheMerge", in: stack.context2) != nil)
    }
}

}
