import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// A small random number generator with a seed (SplitMix64), so that a run can be made again.
struct SeededRandom {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

extension SyncTests {

/// Random saves and syncs on two devices. At the end of each run the two devices must hold the
/// same data, and a full integration (the baseline and all events, replayed in order) must
/// change nothing on either: the merges, one after the other, gave what the events say.
///
/// Each run is 40 steps on a pool of five objects that are made, changed and deleted under
/// fixed identifiers, so the same identifier is made again and again. The seeds below are
/// runs that failed before a fix:
/// - `refusals`: a merge that the delegate refused left a second copy of an object, or an
///   object that no event holds (fixed in 3.1.5, `UnfinishedMergeAddressTests`).
/// - `reattach`: after a detach and a new attach a device replayed its early save without
///   the other device's later changes (fixed in 3.1.5, `ConcurrentEventsUnknownStoreTests`).
///
/// For a long run set `ENSEMBLES_RANDOM_RUNS` to a count: seeds 1 to that count are run for
/// every mix. A failure names its seed and mix and prints the steps.
@Suite("RandomFleet", .serialized)
@MainActor
struct RandomFleetTests {
    let stack = SyncTestStack()

    enum Mix: String, Sendable, CaseIterable {
        /// One sync in five is refused by the delegate.
        case refusals
        /// Devices detach and attach again; no sync is refused.
        case reattach
        /// Both.
        case refusalsAndReattach

        var refusedPercent: Int { self == .reattach ? 0 : 20 }
        var reattaches: Bool { self != .refusals }
    }

    struct Case: Sendable, CustomTestStringConvertible {
        var mix: Mix
        var seed: Int
        var testDescription: String { "\(mix.rawValue) seed \(seed)" }
    }

    /// The count in `ENSEMBLES_RANDOM_RUNS`, when it is set.
    nonisolated static let longRunCount: Int? = {
        guard let text = ProcessInfo.processInfo.environment["ENSEMBLES_RANDOM_RUNS"], let count = Int(text), count > 0 else { return nil }
        return count
    }()
    nonisolated static var isLongRun: Bool { longRunCount != nil }

    /// Runs that failed before a fix, and a few that never did.
    nonisolated static let cases: [Case] = {
        if let count = longRunCount {
            return Mix.allCases.flatMap { mix in (1...count).map { Case(mix: mix, seed: $0) } }
        }
        let refusals = [10, 17, 20, 78, 92, 109].map { Case(mix: .refusals, seed: $0) }
        let reattach = [11, 101].map { Case(mix: .reattach, seed: $0) }
        // An odd and an even seed: the seed picks the app's habit. Seed 18 has three
        // merges that the delegate really refused.
        let both = [3, 18].map { Case(mix: .refusalsAndReattach, seed: $0) }
        return refusals + reattach + both
    }()

    struct Outcome {
        var equal: Bool
        var changedByFullIntegration: Bool
        var refusedMerges = 0
        var steps: [String] = []
        var end = ""
    }

    /// `otherStack` runs the steps on a second pair of devices, for a comparison of two runs.
    /// `oldLookup` makes both devices look objects up in a merge as versions up to 3.1.5 did.
    private func runSteps(_ c: Case, fleet: FleetMix, on otherStack: SyncTestStack? = nil, oldLookup: Bool = false) async throws -> Outcome {
        let stack = otherStack ?? self.stack
        stack.ensemble1.fetchesMergeObjectsAsUpTo315 = oldLookup
        stack.ensemble2.fetchesMergeObjectsAsUpTo315 = oldLookup
        var random = SeededRandom(state: UInt64(c.seed) &* 7919)
        let run = FleetRun(stack, fleet: fleet, habit: AppHabit(save: c.seed % 2 == 0 ? .afterMerge : .never, hold: true))
        let pool = ["p0", "p1", "p2", "p3", "p4"]
        var outcome = Outcome(equal: false, changedByFullIntegration: true)
        func note(_ text: String) { outcome.steps.append("\(text) || 1 [\(run.state(1))] 2 [\(run.state(2))]") }

        // Device 2 joins a device that has data, or both start empty
        if c.seed % 4 < 2 {
            for name in pool.prefix(3) { run.make(name, on: 1) }
            run.save(1)
            try await stack.attachEnsemble(stack.ensemble1)
            try await run.sync(1)
            try await stack.attachEnsemble(stack.ensemble2)
            try await run.sync(2)
        } else {
            try await stack.attachStores()
            try await run.sync(1); try await run.sync(2)
        }

        for step in 0..<40 {
            let device = random.below(2) + 1
            let present = run.names(device)
            switch random.below(100) {
            case 0..<35 where !present.isEmpty:
                let name = present[random.below(present.count)]
                run.set(name, to: Double(step * 10 + device), on: device); run.save(device)
                note("\(step) d\(device) change \(name)")
            case 35..<47:
                if let name = pool.first(where: { !present.contains($0) }) {
                    run.make(name, on: device, value: Double(step * 10 + device)); run.save(device)
                    note("\(step) d\(device) make \(name)")
                }
            case 47..<57 where !present.isEmpty:
                let name = present[random.below(present.count)]
                run.delete([name], on: device); run.save(device)
                note("\(step) d\(device) delete \(name)")
            case 62..<67 where c.mix.reattaches:
                let ensemble = run.ensemble(device)
                try await stack.detachEnsemble(ensemble)
                try await stack.attachEnsemble(ensemble)
                note("\(step) d\(device) detach and attach")
            case 57..<62:
                try await run.sync(device, rebase: true)
                note("\(step) d\(device) sync with rebase")
            default:
                if random.below(100) < c.mix.refusedPercent {
                    // The delegate is only asked when there is something to merge
                    stack.shouldFailMerge = true
                    defer { stack.shouldFailMerge = false }
                    do {
                        try await run.sync(device)
                        note("\(step) d\(device) sync, nothing to refuse")
                    } catch EnsembleError.cancelled {
                        // What a merge throws when the delegate refuses its save
                        outcome.refusedMerges += 1
                        note("\(step) d\(device) sync, merge refused")
                    }
                } else {
                    try await run.sync(device)
                    note("\(step) d\(device) sync")
                }
            }
        }

        // It can take a few merges back and forth
        for round in 0..<8 { try await run.sync(round % 2 + 1) }
        note("after 8 syncs")
        outcome.equal = run.devicesAreEqual

        let before = [run.state(1), run.state(2)]
        stack.ensemble1.eventStore.needsFullIntegration = true
        stack.ensemble2.eventStore.needsFullIntegration = true
        try await run.rounds(3)
        note("after a full integration on both")
        outcome.changedByFullIntegration = [run.state(1), run.state(2)] != before
        outcome.end = "1 [\(run.state(1))] 2 [\(run.state(2))]"
        return outcome
    }

    @Test("Random saves and syncs end with the same data, and a full integration changes nothing", arguments: cases)
    func randomRun(_ c: Case) async throws {
        let outcome = try await runSteps(c, fleet: .bothNew)
        let steps = outcome.steps.joined(separator: "\n")
        #expect(outcome.equal, "\(c.testDescription): the devices differ\n\(steps)")
        #expect(!outcome.changedByFullIntegration, "\(c.testDescription): a full integration changed a device\n\(steps)")
        // A kept seed must still hold what it is kept for. A long run takes seeds as they
        // come, and some of those refuse nothing.
        if !Self.isLongRun, c.mix.refusedPercent > 0 { #expect(outcome.refusedMerges > 0, "\(c.testDescription): no merge was refused") }
    }

    /// The object lookup of a merge changed after 3.1.5, for its time (`MergeObjectLookup`).
    /// The same run with the old lookup must leave the same data after every step.
    @Test("A random run gives the same data at every step with the old and the new object lookup", arguments: cases)
    func sameWithTheOldObjectLookup(_ c: Case) async throws {
        let new = try await runSteps(c, fleet: .bothNew)
        let old = try await runSteps(c, fleet: .bothNew, on: SyncTestStack(), oldLookup: true)
        #expect(new.steps == old.steps, "\(c.testDescription)\nnew:\n\(new.steps.joined(separator: "\n"))\nold:\n\(old.steps.joined(separator: "\n"))")
        #expect(new.steps.count > 20 && new.refusedMerges == old.refusedMerges)
    }

    /// The check of the check: the same run on devices that select events as 3.1.4 did must
    /// fail. If it passes, the random steps no longer reach the fault they were kept for.
    @Test("The random run finds the 3.1.4 fault")
    func findsTheOldFault() async throws {
        let outcome = try await runSteps(Case(mix: .reattach, seed: 101), fleet: .bothOld)
        #expect(!outcome.equal && outcome.changedByFullIntegration, "\(outcome.end)")
    }
}
}
