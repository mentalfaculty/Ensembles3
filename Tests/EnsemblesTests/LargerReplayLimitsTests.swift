import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// Two limits of the closed replay set (see `RevisionManager.fetchStoreModificationEventsConcurrent`).
@Suite("LargerReplayLimits", .serialized)
@MainActor
struct LargerReplayLimitsTests {
    let stack = SyncTestStack()

    /// A closed set can hold an event that this device merged before. If the app has since stopped passing that
    /// event's model version, the merge now stops with `unknownModelVersion`, where versions up to 3.1.4 replayed the
    /// device's early save alone and went on with an old value. The merge works again when the app passes the version.
    /// (A rebase on another device also ends it, because events before the baseline are removed before the merge.
    /// That was seen in a one-off run after a re-attach; it is not pinned here.)
    @Test("An event of a model version the app no longer passes in stops the merge until the version is known again",
          arguments: [FleetMix.bothNew, .bothOld])
    func modelVersionNoLongerPassed(fleet: FleetMix) async throws {
        let run = FleetRun(stack, fleet: fleet, habit: AppHabit(save: .afterMerge, hold: true))
        run.make("x", on: 1); run.save(1)
        try await stack.attachEnsemble(stack.ensemble1)
        try await run.sync(1)
        try await stack.attachEnsemble(stack.ensemble2)
        try await run.sync(2)
        run.set("x", to: 10, on: 1); run.save(1)       // device 1's early save
        run.set("x", to: 20, on: 2); run.save(2)
        try await run.sync(2)
        run.make("other", on: 2); run.save(2)
        try await run.sync(1)                           // device 1 merges device 2's first save

        // From here the app on device 1 does not know the model version of that merged save.
        let eventStore = stack.ensemble1.eventStore
        let ownStore = try #require(eventStore.persistentStoreIdentifier)
        let merged = try eventStore.fetchNonBaselineEvents().filter { event in
            try event.type == .save && eventStore.fetchEventRevision(eventId: event.id)?.persistentStoreIdentifier != ownStore
        }
        try #require(merged.count == 1)
        try eventStore.updateEventModelVersion(id: merged[0].id, modelVersion: "md5-of-a-model-the-app-does-not-pass", modelVersionIdentifier: "v0")

        try await run.sync(2)
        if fleet.isOld(1) {
            // As up to 3.1.4: the merged save is not in the replayed set, the merge works, and device 1 keeps its old value.
            try await run.sync(1)
            #expect(run.state(1) == "other=0 x=10" && run.state(2) == "other=0 x=20", "\(run.story)")
        } else {
            await #expect(throws: EnsembleError.unknownModelVersion) { try await run.sync(1) }
            #expect(run.state(1) == "x=20", "device 1 keeps what it had: \(run.story)")
            try await run.sync(2)                       // the other device is not held up

            try eventStore.updateEventModelVersion(id: merged[0].id, modelVersion: merged[0].modelVersion, modelVersionIdentifier: merged[0].modelVersionIdentifier)
            try await run.rounds(4)
            #expect(run.state(1) == "other=0 x=20" && run.state(2) == "other=0 x=20", "\(run.story)")
        }
    }

    /// Device 1 saves and syncs, but its merge save is refused every time. A sync that cannot merge stops before it
    /// uploads, so device 1's saves stay on the device and the set that device 2 replays does not grow with them.
    /// Device 2 goes on. When device 1 merges again, its saves arrive together, and both devices end equal.
    /// The test refuses the merge save; a merge that throws (`unknownModelVersion`) stops before the upload in the
    /// same place, by reading. The size of the replayed set is not measured here.
    @Test("A device whose merges never complete does not hold up the other one", arguments: [FleetMix.bothNew, .bothOld])
    func mergesNeverComplete(fleet: FleetMix) async throws {
        let run = FleetRun(stack, fleet: fleet, habit: AppHabit(save: .beforeSync, hold: false))
        run.make("x", on: 1); run.save(1)
        try await stack.attachEnsemble(stack.ensemble1)
        try await run.sync(1)
        try await stack.attachEnsemble(stack.ensemble2)
        try await run.sync(2)

        let rounds = 12
        for round in 1...rounds {
            stack.shouldFailMerge = true
            run.make("a\(round)", on: 1); run.set("x", to: Double(round), on: 1); run.save(1)
            _ = try? await run.sync(1)
            stack.shouldFailMerge = false
            run.make("b\(round)", on: 2); run.save(2)
            try await run.sync(2)
        }
        #expect(!run.names(1).contains("b1"), "device 1 must not have merged in this test")
        #expect(!run.names(2).contains("a\(rounds)"), "a sync that cannot merge does not upload: \(run.story)")

        try await run.rounds(4)
        #expect(run.devicesAreEqual, "\(run.story)")
        #expect(run.names(1).count == 1 + 2 * rounds && run.parent("x", 1)?.value(forKey: "doubleProperty") as? Double == Double(rounds), "\(run.story)")
    }
}
}
