import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// The order of an ordered to-many relationship after a merge. A test child's name is its
/// global identifier, so a list is written as the names of its children.
extension SyncTests {
    @Suite("OrderedListMerge", .serialized)
    @MainActor
    struct OrderedListMergeTests {

        /// Two devices with the lists "owner" (e c a d b) and "other" (x), synced.
        @MainActor
        final class World {
            let stack: SyncTestStack
            var contexts: [NSManagedObjectContext] { [stack.context1, stack.context2] }
            var ensembles: [CoreDataEnsemble] { [stack.ensemble1, stack.ensemble2] }

            init(old: [Bool] = [false, false], batchSizes: [String: Int]? = nil) async throws {
                stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSizes)
                try await stack.attachStores()
                for (ensemble, isOld) in zip(ensembles, old) { ensemble.eventStore.ordersListsAsUpTo324 = isOld }
                let context = stack.context1
                stack.insertParent(name: "owner", in: context)
                stack.insertParent(name: "other", in: context)
                parent("owner", 0).setValue(NSOrderedSet(array: ["e", "c", "a", "d", "b"].map { stack.insertChild(name: $0, in: context) }), forKey: "orderedChildren")
                parent("other", 0).setValue(NSOrderedSet(object: stack.insertChild(name: "x", in: context)), forKey: "orderedChildren")
                stack.save(context)
                try await sync()
                #expect(list(0) == ["e", "c", "a", "d", "b"] && list(1) == list(0))
            }

            func sync() async throws {
                try await stack.syncChangesAndSuppressRebase()
                try await stack.syncChangesAndSuppressRebase()
            }
            func parent(_ name: String, _ device: Int) -> NSManagedObject {
                stack.fetchParents(in: contexts[device]).first { $0.value(forKey: "name") as? String == name }!
            }
            func child(_ name: String, _ device: Int) -> NSManagedObject {
                stack.fetchChildren(in: contexts[device]).first { $0.value(forKey: "name") as? String == name }!
            }
            func list(_ device: Int, of owner: String = "owner") -> [String] {
                contexts[device].reset()
                return (parent(owner, device).value(forKey: "orderedChildren") as! NSOrderedSet).array.map { ($0 as! NSManagedObject).value(forKey: "name") as! String }
            }
            func lists(_ device: Int) -> [[String]] { [list(device), list(device, of: "other")] }
            /// One save. The pause keeps the time order of the saves the same in every run.
            func edit(_ device: Int, _ owner: String = "owner", _ change: (NSMutableOrderedSet) -> Void) async throws {
                try await Task.sleep(nanoseconds: 3_000_000)
                contexts[device].reset()
                change(parent(owner, device).mutableOrderedSetValue(forKey: "orderedChildren"))
                stack.save(contexts[device])
            }
            func add(_ name: String, at index: Int, _ device: Int) async throws {
                try await edit(device) { $0.insert(self.stack.insertChild(name: name, in: self.contexts[device]), at: index) }
            }
            /// Merges again from the baseline and all events, on both devices.
            func fullIntegration() async throws {
                for ensemble in ensembles { ensemble.eventStore.needsFullIntegration = true }
                try await sync()
            }
            func newBaseline() async throws {
                try await stack.rebaseEnsemble(stack.ensemble1)
                try await stack.syncChanges()
                try await stack.syncChanges()
            }
        }

        // MARK: One device edits

        enum Edit: String, CaseIterable { case move, addFront, addEnd, takeOut, savedThenPlaced, fromOtherList, outAndBack }

        @Test("What one person made is what both devices show", arguments: Edit.allCases, [false, true])
        func oneEditor(edit: Edit, otherDeviceSaves: Bool) async throws {
            let world = try await World()
            if otherDeviceSaves {
                world.parent("other", 1).setValue(3.0, forKey: "doubleProperty")
                world.stack.save(world.contexts[1])
            }
            switch edit {
            case .move: try await world.edit(0) { $0.moveObjects(at: IndexSet(integer: 4), to: 0) }
            case .addFront: try await world.add("n", at: 0, 0)
            case .addEnd: try await world.add("n", at: 5, 0)
            case .takeOut: try await world.edit(0) { $0.removeObject(at: 2) }
            case .savedThenPlaced:
                world.stack.insertChild(name: "n", in: world.contexts[0])
                world.stack.save(world.contexts[0])
                try await world.edit(0) { $0.insert(world.child("n", 0), at: 0) }
            case .fromOtherList: try await world.edit(0) { $0.insert(world.child("x", 0), at: 0) }
            case .outAndBack:
                try await world.edit(0) { $0.removeObject(at: 0) }
                try await world.edit(0) { $0.insert(world.child("e", 0), at: 0) }
            }
            let wanted = world.lists(0)
            try await world.sync()
            #expect(world.lists(0) == wanted)
            #expect(world.lists(1) == wanted)
            try await world.fullIntegration()
            #expect(world.lists(0) == wanted, "after a full integration")
            #expect(world.lists(1) == wanted, "after a full integration")
            try await world.newBaseline()
            try await world.fullIntegration()
            #expect(world.lists(0) == wanted, "after a new baseline")
            #expect(world.lists(1) == wanted, "after a new baseline")
        }

        @Test("With merge batch sizes the order is the same")
        func batchSizes() async throws {
            let world = try await World(batchSizes: ["Parent": 1, "Child": 2])
            try await world.edit(0) { $0.removeObject(at: 0) }
            try await world.edit(0) { $0.insert(world.child("e", 0), at: 0) }
            try await world.add("X", at: 4, 0)
            let wanted = world.lists(0)
            try await world.sync()
            #expect(world.lists(0) == wanted)
            #expect(world.lists(1) == wanted)
        }

        // MARK: Two devices edit

        @Test("Two devices that both add end with one order", arguments: [(1, 3), (4, 2), (5, 0), (0, 0)])
        func bothAdd(first: Int, second: Int) async throws {
            let world = try await World()
            try await world.add("X", at: first, 0)
            try await world.add("Y", at: second, 1)
            try await world.sync()
            #expect(world.list(0) == world.list(1))
            #expect(world.list(0).sorted() == ["X", "Y", "a", "b", "c", "d", "e"])
            let order = world.list(0)
            try await world.fullIntegration()
            #expect(world.list(0) == order && world.list(1) == order)
        }

        /// Several saves on each device before they sync: moves, adds, children taken out and
        /// put back, deletes, moves between the lists.
        private func randomEdits(_ world: World, seed: UInt64, round: Int) async throws {
            var random = SeededGenerator(state: seed &* 1000 &+ UInt64(round))
            for step in 0..<Int.random(in: 2...8, using: &random) {
                let device = Int.random(in: 0...1, using: &random)
                let owner = Int.random(in: 0...3, using: &random) == 0 ? "other" : "owner"
                let operation = Int.random(in: 0...5, using: &random)
                let place = Double.random(in: 0..<1, using: &random), from = Double.random(in: 0..<1, using: &random)
                let context = world.contexts[device]
                let mine = world.list(device, of: owner)
                let elsewhere = world.stack.fetchChildren(in: context).compactMap { $0.value(forKey: "name") as? String }.filter { !mine.contains($0) }.sorted()
                try await world.edit(device, owner) { set in
                    let index = Int(from * Double(set.count))
                    switch operation {
                    case 0, 1: if set.count > 1 { set.moveObjects(at: IndexSet(integer: index), to: Int(place * Double(set.count))) }
                    case 2: set.insert(world.stack.insertChild(name: "\(["m", "f", "t", "A"][step % 4])\(round)\(step)\(device)", in: context), at: Int(place * Double(set.count + 1)))
                    case 3: if set.count > 1 { set.removeObject(at: index) }
                    case 4: if set.count > 1 { context.delete(set[index] as! NSManagedObject) }
                    default:
                        guard !elsewhere.isEmpty else { return }
                        set.insert(world.child(elsewhere[Int(from * Double(elsewhere.count))], device), at: Int(place * Double(set.count + 1)))
                    }
                }
            }
        }

        nonisolated static var seeds: [UInt64] { Array(1...UInt64(ProcessInfo.processInfo.environment["ENSEMBLES_RANDOM_RUNS"].flatMap(Int.init) ?? 3)) }

        @Test("Random edits on two devices end with one order, and with the children the old merge gives", arguments: seeds)
        func randomFleet(seed: UInt64) async throws {
            let world = try await World(), old = try await World(old: [true, true])
            for round in 0..<3 {
                try await randomEdits(world, seed: seed, round: round)
                try await world.sync()
                let lists = world.lists(0)
                #expect(world.lists(1) == lists, "round \(round)")
                try await world.fullIntegration()
                #expect(world.lists(0) == lists, "round \(round), full integration")
                #expect(world.lists(1) == lists, "round \(round), full integration")
                // Only the first round has the same input in both worlds.
                if round == 0 {
                    try await randomEdits(old, seed: seed, round: round)
                    try await old.sync()
                    for device in 0...1 { #expect(old.lists(device).map { $0.sorted() } == world.lists(device).map { $0.sorted() }) }
                }
            }
            try await world.newBaseline()
            let lists = world.lists(0)
            #expect(world.lists(1) == lists, "after a new baseline")
            try await world.fullIntegration()
            #expect(world.lists(0) == lists && world.lists(1) == lists, "after a new baseline, full integration")
        }

        /// A new baseline holds one device's adds while the other device's saves, made without
        /// knowing them, are not in the cloud yet.
        @Test("A new baseline made while the other device has unsent edits leaves one order", arguments: seeds)
        func baselineWithUnsentEdits(seed: UInt64) async throws {
            let world = try await World()
            var random = SeededGenerator(state: seed)
            for round in 0..<3 {
                for step in 0..<10 {
                    let device = Int.random(in: 0...1, using: &random), count = world.list(device).count
                    if Bool.random(using: &random) {
                        try await world.add("n\(round)\(step)\(device)", at: Int.random(in: 0...count, using: &random), device)
                    } else {
                        let from = Int.random(in: 0..<count, using: &random), to = Int.random(in: 0..<count, using: &random)
                        try await world.edit(device) { $0.moveObjects(at: IndexSet(integer: from), to: to) }
                    }
                }
                try await world.stack.rebaseEnsemble(world.ensembles[Int.random(in: 0...1, using: &random)])
                try await world.sync()
                let list = world.list(0)
                #expect(world.list(1) == list, "round \(round)")
                try await world.fullIntegration()
                #expect(world.list(0) == list && world.list(1) == list, "round \(round), full integration")
            }
        }

        @Test("An owner that is deleted and made again keeps one order", arguments: ["before", "between", "after"])
        func ownerMadeAgain(otherAdds: String) async throws {
            let world = try await World()
            if otherAdds == "before" { try await world.add("Y", at: 0, 1) }
            let context = world.contexts[0]
            context.reset()
            context.delete(world.parent("owner", 0))
            world.stack.save(context)
            try await Task.sleep(nanoseconds: 3_000_000)
            if otherAdds == "between" {
                try await world.add("Y", at: 0, 1)
                try await Task.sleep(nanoseconds: 3_000_000)
            }
            world.stack.insertParent(name: "owner", in: context)
            world.parent("owner", 0).setValue(NSOrderedSet(array: ["r", "e", "p"].map { world.stack.insertChild(name: $0, in: context) }), forKey: "orderedChildren")
            world.stack.save(context)
            if otherAdds == "after" { try await world.add("Y", at: 0, 1) }
            try await world.sync()
            let list = world.list(0)
            #expect(world.list(1) == list)
            try await world.newBaseline()
            try await world.fullIntegration()
            #expect(world.list(0) == list && world.list(1) == list)
        }

        /// An app update can drop an old model version that events merged long ago still name.
        @Test("An event merged before, of a model the app no longer has, does not stop a later merge")
        func mergedEventOfUnknownModel() async throws {
            let world = try await World()
            for device in 0...1 {
                world.parent("other", device).setValue(1.0 + Double(device), forKey: "doubleProperty")
                world.stack.save(world.contexts[device])
                try await world.sync()
            }
            let eventStore = world.stack.ensemble2.eventStore
            let merged = try #require(try eventStore.fetchNonBaselineEvents().first)
            try eventStore.updateEventModelVersion(id: merged.id, modelVersion: "md5gone", modelVersionIdentifier: "gone")
            try await world.edit(0) { $0.moveObjects(at: IndexSet(integer: 4), to: 0) }
            let list = world.list(0)
            try await world.stack.syncEnsembleAndSuppressRebase(world.stack.ensemble1)
            try await world.stack.syncEnsembleAndSuppressRebase(world.stack.ensemble2)
            #expect(world.list(1) == list)
        }

        // MARK: Saves

        @Test("Merging again with nothing new does not save")
        func mergeOfUnchangedDataDoesNotSave() async throws {
            let world = try await World()
            try await world.add("X", at: 4, 0)
            try await world.add("Y", at: 2, 1)
            try await world.sync()
            try await world.fullIntegration()
            nonisolated(unsafe) var saves = 0
            world.stack.didMergeBlock = { _ in saves += 1 }
            try await world.fullIntegration()
            #expect(saves == 0)
        }

        @Test("An app that saves after each merge save can finish its sync")
        func appSavesAfterEachMergeSave() async throws {
            let world = try await World()
            try await world.add("X", at: 4, 0)
            try await world.add("Y", at: 2, 1)
            try await world.stack.syncEnsembleAndSuppressRebase(world.stack.ensemble2)
            nonisolated(unsafe) var saves = 0
            let stack = world.stack
            stack.didMergeBlock = { ensemble in
                guard ensemble === stack.ensemble1, saves < 20 else { return }
                saves += 1
                let name = "reaction\(saves)"
                stack.context1.performAndWait {
                    stack.insertParent(name: name, in: stack.context1)
                    stack.save(stack.context1)
                }
            }
            try await stack.syncEnsembleAndSuppressRebase(stack.ensemble1)
            #expect(saves == 1)
            stack.didMergeBlock = nil
            try await world.sync()
            #expect(world.list(0) == world.list(1))
        }

        // MARK: Old and new versions together

        @Test("With one old device, the order rests after a sync, and the next edit makes it one", arguments: seeds, [0, 1])
        func oldAndNew(seed: UInt64, oldDevice: Int) async throws {
            let world = try await World(old: [oldDevice == 0, oldDevice == 1])
            try await randomEdits(world, seed: seed, round: 0)
            try await world.sync()
            let first = [world.lists(0), world.lists(1)]
            for _ in 0..<3 {
                // A save that does not touch the lists, so that there is something to merge.
                for device in 0...1 {
                    world.parent("other", device).setValue(Double.random(in: 0...1), forKey: "doubleProperty")
                    world.stack.save(world.contexts[device])
                }
                try await world.sync()
                #expect([world.lists(0), world.lists(1)] == first)
            }
            for owner in ["owner", "other"] where world.list(0, of: owner).count > 1 {
                try await world.edit(1 - oldDevice, owner) { $0.moveObjects(at: IndexSet(integer: 0), to: $0.count - 1) }
                let wanted = world.list(1 - oldDevice, of: owner)
                try await world.sync()
                #expect(world.list(0, of: owner) == wanted)
                #expect(world.list(1, of: owner) == wanted)
            }
        }

        @Test("Lists that an old version left different become one at a full integration or an edit", arguments: [false, true])
        func healsOldDifference(byEdit: Bool) async throws {
            let world = try await World(old: [true, true])
            try await world.add("X", at: 4, 0)
            try await world.add("Y", at: 2, 1)
            try await world.sync()
            #expect(world.list(0) != world.list(1), "control: the old merge leaves them different")
            for ensemble in world.ensembles { ensemble.eventStore.ordersListsAsUpTo324 = false }
            for device in 0...1 {
                world.parent("other", device).setValue(4.0 + Double(device), forKey: "doubleProperty")
                world.stack.save(world.contexts[device])
            }
            try await world.sync()
            #expect(world.list(0) != world.list(1), "an update alone changes nothing")
            if byEdit {
                try await world.edit(1) { $0.moveObjects(at: IndexSet(integer: 0), to: 1) }
                let wanted = world.list(1)
                try await world.sync()
                #expect(world.list(0) == wanted && world.list(1) == wanted)
            } else {
                try await world.fullIntegration()
                #expect(world.list(0) == world.list(1))
            }
        }
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
