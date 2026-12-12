import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// The property that makes a merge right, checked on random histories.
///
/// A merge replays a set of events in their order (global count, then time) on top of a store
/// that already holds every other event. That gives the same store as a replay of all events
/// when the set is the END of that order: it holds every event the device has not merged, and
/// every event since the baseline that sorts at or after its first event. An event left out
/// then sorts before everything replayed, so it cannot be newer than what the replay writes.
///
/// The histories here are made by a small model of three or four devices that save and merge
/// in a random order, with a random baseline. The rule of 3.1.4 and before, and of Ensembles 2,
/// leaves holes in the set; the last test makes sure these histories can show that.
@Suite("ReplaySetProperty")
struct ReplaySetPropertyTests {

    struct ModelEvent {
        var store: Int
        var revision: Int64
        var count: Int64
        var time: Double
        /// What the device had merged of each other store when it made the event. A store it
        /// had merged nothing of is not in it.
        var knows: [Int: Int64]
    }

    struct History {
        var events: [ModelEvent] = []
        var baselineCount: Int64 = 0
        /// For device 0: what it had merged of each store (its own included) at its last merge.
        var mergedByDevice0: [Int: Int64] = [:]
    }

    /// Devices save, and merge everything that exists, in a random order.
    static func makeHistory(seed: Int) -> History {
        var random = SeededRandom(state: UInt64(seed) &* 2654435761 &+ 99)
        let deviceCount = 3 + random.below(2)
        var history = History()
        var revision = [Int64](repeating: -1, count: deviceCount)
        var maxCount = [Int64](repeating: 0, count: deviceCount)
        var known = [[Int: Int64]](repeating: [:], count: deviceCount)
        var time = 0.0

        func latest(_ events: [ModelEvent]) -> [Int: Int64] {
            var result: [Int: Int64] = [:]
            for event in events { result[event.store] = max(result[event.store] ?? -1, event.revision) }
            return result
        }

        for _ in 0..<(18 + random.below(14)) {
            let device = random.below(deviceCount)
            let merges = random.below(100) < 35
            if merges {
                // The device takes in every event there is, then records the merge
                for (store, rev) in latest(history.events) where store != device { known[device][store] = rev }
                maxCount[device] = max(maxCount[device], history.events.map(\.count).max() ?? 0)
            }
            revision[device] += 1
            maxCount[device] += 1
            time += 1
            history.events.append(ModelEvent(store: device, revision: revision[device], count: maxCount[device], time: time, knows: known[device]))
            if merges, device == 0 {
                history.mergedByDevice0 = known[0]
                history.mergedByDevice0[0] = revision[0]
            }
        }

        // A baseline that holds every event up to a count. A count is higher than the count of
        // every event its event knows, so such a baseline holds what its events know.
        let highest = history.events.map(\.count).max() ?? 0
        history.baselineCount = Int64(random.below(Int(highest / 2) + 1))
        return history
    }

    struct Loaded {
        var setup: TestEventStoreSetup
        var manager: RevisionManager
        var stored: [(model: ModelEvent, event: StoreModificationEvent)]
        var unmerged: [StoreModificationEvent]
    }

    /// Puts the history into an event store as device 0 holds it: the baseline, and every event after it.
    static func load(_ history: History) throws -> Loaded {
        let setup = try TestEventStoreSetup(loadTestModel: true)
        func identifier(_ store: Int) -> String { store == 0 ? setup.persistentStoreIdentifier : "store\(store)" }

        let folded = history.events.filter { $0.count <= history.baselineCount }
        var baselineRevisions: [Int: Int64] = [:]
        for event in folded { baselineRevisions[event.store] = max(baselineRevisions[event.store] ?? -1, event.revision) }
        let baseline = try setup.eventStore.insertEvent(uniqueIdentifier: UUID().uuidString, type: .baseline, timestamp: 0, globalCount: history.baselineCount)
        try setup.eventStore.insertRevision(persistentStoreIdentifier: identifier(0), revisionNumber: baselineRevisions[0] ?? -1, eventId: baseline.id, isEventRevision: true)
        for (store, revision) in baselineRevisions where store != 0 {
            try setup.eventStore.insertRevision(persistentStoreIdentifier: identifier(store), revisionNumber: revision, eventId: baseline.id, isEventRevision: false)
        }

        var stored: [(model: ModelEvent, event: StoreModificationEvent)] = []
        var unmerged: [StoreModificationEvent] = []
        for model in history.events where model.count > history.baselineCount {
            let event = try setup.addModEvent(store: identifier(model.store), revision: model.revision, globalCount: model.count, timestamp: model.time)
            for (store, revision) in model.knows {
                try setup.eventStore.insertRevision(persistentStoreIdentifier: identifier(store), revisionNumber: revision, eventId: event.id, isEventRevision: false)
            }
            stored.append((model, event))
            if model.revision > (history.mergedByDevice0[model.store] ?? -1) { unmerged.append(event) }
        }
        return Loaded(setup: setup, manager: RevisionManager(eventStore: setup.eventStore), stored: stored, unmerged: unmerged)
    }

    /// The events since the baseline that sort at or after the first event of the set, and are not in it.
    static func holes(in set: [StoreModificationEvent], of loaded: Loaded) -> [ModelEvent] {
        let chosen = Set(set.map(\.id))
        guard let firstCount = loaded.stored.filter({ chosen.contains($0.event.id) }).map(\.model.count).min() else { return [] }
        return loaded.stored.filter { $0.model.count >= firstCount && !chosen.contains($0.event.id) }.map(\.model)
    }

    @Test("The events of a merge are the end of the order: no event since the baseline is left out after the first one", arguments: Array(1...60))
    func replaySetIsTheEndOfTheOrder(seed: Int) throws {
        let loaded = try Self.load(Self.makeHistory(seed: seed))
        guard !loaded.unmerged.isEmpty else { return }

        let set = try loaded.manager.recursivelyFetchStoreModificationEventsConcurrent(with: loaded.unmerged)

        let chosen = Set(set.map(\.id))
        #expect(loaded.unmerged.allSatisfy { chosen.contains($0.id) }, "seed \(seed): an event that is not merged yet is not in the set")
        let holes = Self.holes(in: set, of: loaded)
        #expect(holes.isEmpty, "seed \(seed): left out: \(holes.map { "store \($0.store) revision \($0.revision) count \($0.count)" })")
    }

    @Test("These histories show the holes of the 3.1.4 rule")
    func oldRuleLeavesHoles() throws {
        var seedsWithHoles = 0, seedsWithWork = 0
        for seed in 1...60 {
            let loaded = try Self.load(Self.makeHistory(seed: seed))
            guard !loaded.unmerged.isEmpty else { continue }
            seedsWithWork += 1
            loaded.manager.selectsConcurrentEventsAsUpTo314 = true
            let set = try loaded.manager.recursivelyFetchStoreModificationEventsConcurrent(with: loaded.unmerged)
            if !Self.holes(in: set, of: loaded).isEmpty { seedsWithHoles += 1 }
        }
        #expect(seedsWithWork >= 40)
        #expect(seedsWithHoles >= 3, "\(seedsWithHoles) of \(seedsWithWork) histories show a hole")
    }
}
