import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {

/// The same saves and syncs run on two pairs of devices. One pair looks objects up in a merge
/// as versions up to 3.1.5 did, the other pair as now (`MergeObjectLookup`). After every step
/// the two pairs must hold the same data: the lookup changed the time of a merge, not its
/// result.
///
/// Each story also runs with a merge batch size, where a merge saves part of its objects
/// before it looks up the next ones, so a lookup meets saved and unsaved objects together.
@Suite("MergeLookupEquivalence", .serialized)
@MainActor
struct MergeLookupEquivalenceTests {

    enum Story: String, Sendable, CaseIterable {
        /// A new device joins a device that has data: a full integration of everything.
        case firstSync
        /// Both devices change the same values and links, and make the same object.
        case conflicts
        /// Deletions against changes, deletions on both, and objects made again.
        case deletions
        /// A deletion reaches the other device folded into a new baseline, so its full
        /// integration removes an object that no event holds.
        case baselineWithoutAnObject
    }

    struct Case: Sendable, CustomTestStringConvertible {
        var story: Story
        var batched: Bool
        var testDescription: String { "\(story.rawValue)\(batched ? " batched" : "")" }
    }

    nonisolated static let cases: [Case] = Story.allCases.flatMap { story in [false, true].map { Case(story: story, batched: $0) } }

    /// One pair of devices and the record of its states.
    @MainActor
    final class Pair {
        let stack: SyncTestStack
        let run: FleetRun
        private(set) var record: [String] = []

        init(batched: Bool, asUpTo315: Bool) {
            stack = SyncTestStack(rootDirectory: nil, batchSizes: batched ? ["Parent": 3, "Child": 2] : nil)
            run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .beforeSync, hold: true))
            stack.ensemble1.fetchesMergeObjectsAsUpTo315 = asUpTo315
            stack.ensemble2.fetchesMergeObjectsAsUpTo315 = asUpTo315
        }

        func note(_ text: String) { record.append("\(text): 1 [\(run.state(1))] 2 [\(run.state(2))]") }

        @discardableResult
        func child(_ name: String, of parent: String?, on device: Int) -> NSManagedObject {
            let child = stack.insertChild(name: name, in: run.context(device))
            if let parent { child.setValue(run.parent(parent, device), forKey: "parentWithSiblings") }
            return child
        }

        func move(_ child: String, to parent: String?, on device: Int) {
            let context = run.context(device)
            stack.fetchChild(named: child, in: context)?.setValue(parent.flatMap { run.parent($0, device) }, forKey: "parentWithSiblings")
        }

        /// Syncs the devices in this order, with a note after each sync.
        func sync(_ devices: [Int], _ text: String) async throws {
            for (index, device) in devices.enumerated() {
                try await run.sync(device)
                note("\(text), sync \(index + 1) on \(device)")
            }
        }

        /// Six parents, each with one child, on both devices.
        func shareSixParents() async throws {
            try await stack.attachStores()
            for index in 0..<6 {
                run.make("p\(index)", on: 1, value: Double(index))
                child("c\(index)", of: "p\(index)", on: 1)
            }
            run.save(1)
            try await sync([1, 2, 1], "six parents shared")
        }

        func play(_ story: Story) async throws {
            switch story {
            case .firstSync:
                for index in 0..<12 {
                    run.make("p\(index)", on: 1, value: Double(index))
                    child("c\(index)a", of: "p\(index)", on: 1)
                    child("c\(index)b", of: "p\(index)", on: 1)
                }
                child("alone", of: nil, on: 1)
                run.save(1)
                try await stack.attachEnsemble(stack.ensemble1)
                try await sync([1], "device 1 attached with data")
                try await stack.attachEnsemble(stack.ensemble2)
                try await sync([2, 1], "device 2 joined")
                run.set("p3", to: 33, on: 2)
                move("c4a", to: "p5", on: 2)
                run.save(2)
                try await sync([2, 1, 2], "device 2 changed two objects")

            case .conflicts:
                try await shareSixParents()
                run.set("p0", to: 11, on: 1); move("c0", to: "p1", on: 1); run.make("both", on: 1, value: 1); run.make("only1", on: 1)
                child("bothChild", of: "p4", on: 1)
                run.save(1)
                run.set("p0", to: 22, on: 2); move("c0", to: "p2", on: 2); run.make("both", on: 2, value: 2); run.set("p3", to: 33, on: 2)
                move("c3", to: nil, on: 2); child("bothChild", of: "p5", on: 2)
                run.save(2)
                try await sync([1, 2, 1, 2], "both changed the same objects")
                // Two saves on one device against one on the other, and the other syncs first
                run.set("p1", to: 100, on: 1); run.save(1)
                run.set("p1", to: 101, on: 1); move("c1", to: "p0", on: 1); run.save(1)
                run.set("p1", to: 200, on: 2); move("c1", to: "p3", on: 2); run.save(2)
                try await sync([2, 1, 2, 1], "two saves against one")

            case .deletions:
                try await shareSixParents()
                // Parent to children is a cascade: p0 takes c0 with it
                run.delete(["p0", "c1", "p4"], on: 1); run.save(1)
                run.set("p0", to: 5, on: 2); child("n0", of: "p0", on: 2); move("c1", to: "p2", on: 2); run.save(2)
                run.delete(["p2", "p4"], on: 2); run.save(2)
                try await sync([1, 2, 1, 2], "deletions against changes")
                // The same names made again
                run.make("p0", on: 1, value: 9); child("c0", of: "p0", on: 1); run.save(1)
                run.make("p4", on: 2, value: 8); child("c1", of: "p3", on: 2); run.save(2)
                try await sync([1, 2, 1, 2], "made again")
                run.delete(["p0"], on: 2); run.save(2)
                run.set("p0", to: 10, on: 1); run.save(1)
                try await sync([2, 1, 2, 1], "deleted again against a change")
                stack.ensemble1.eventStore.needsFullIntegration = true
                stack.ensemble2.eventStore.needsFullIntegration = true
                try await sync([1, 2, 1], "full integration on both")

            case .baselineWithoutAnObject:
                try await shareSixParents()
                run.delete(["p5", "c2"], on: 2); run.save(2)
                try await run.sync(2)
                try await run.sync(2, rebase: true)
                note("device 2 deleted and made a new baseline")
                run.make("late", on: 1, value: 1); child("lateChild", of: "p2", on: 1); run.save(1)
                try await sync([1, 2, 1, 2], "device 1 took the new baseline")
            }
        }
    }

    /// Collects log lines from `LogCapture.observer`, which may be called on any thread.
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) { lock.withLock { storage.append(line) } }
        var all: [String] { lock.withLock { storage } }
    }

    /// The comparison below proves nothing if both pairs run the same code. The old lookup
    /// logs a line, so a merge shows which lookup it used.
    @Test("A merge uses the new lookup, and the old one only with the test switch", arguments: [false, true])
    func whichLookupAMergeUses(oldLookup: Bool) async throws {
        let lines = Lines()
        // An ensemble does its work in a task it starts when it is made, so it is made inside the capture
        let stack = LogCapture.$observer.withValue({ message, _ in lines.append(message) }) { SyncTestStack() }
        #expect(!stack.ensemble1.fetchesMergeObjectsAsUpTo315 && !stack.ensemble2.fetchesMergeObjectsAsUpTo315, "off unless a test sets it")
        stack.ensemble2.fetchesMergeObjectsAsUpTo315 = oldLookup
        let run = FleetRun(stack, fleet: .bothNew, habit: AppHabit(save: .beforeSync, hold: true))

        try await stack.attachStores()
        run.make("p0", on: 1); run.make("p1", on: 1)
        stack.insertChild(name: "c0", in: stack.context1).setValue(run.parent("p0", 1), forKey: "parentWithSiblings")
        run.save(1)
        try await run.rounds(2)
        run.set("p0", to: 5, on: 1); run.delete(["p1"], on: 1); run.save(1)
        try await run.rounds(2)
        stack.ensemble2.eventStore.needsFullIntegration = true
        try await run.sync(2)
        #expect(run.state(2) == "c0>p0 p0=5" && run.devicesAreEqual)

        let old = lines.all.filter { $0.contains("as versions up to 3.1.5 did") }
        #expect(lines.all.contains { $0.contains("full integration") }, "the capture must reach the merge of device 2")
        if oldLookup {
            #expect(old.contains { $0.contains("with one of the IDs") })
            #expect(old.contains { $0.contains("with none of the IDs") })
            #expect(old.contains { $0.contains("which of the IDs exist") })
        } else {
            #expect(old.isEmpty, "\(old)")
        }
    }

    @Test("A story of saves and syncs gives the same data at every step with the old and the new object lookup", arguments: cases)
    func sameDataAtEveryStep(_ c: Case) async throws {
        let new = Pair(batched: c.batched, asUpTo315: false)
        try await new.play(c.story)
        let old = Pair(batched: c.batched, asUpTo315: true)
        try await old.play(c.story)

        #expect(new.record == old.record, "\(c.testDescription)\nnew:\n\(new.record.joined(separator: "\n"))\nold:\n\(old.record.joined(separator: "\n"))")
        #expect(new.run.devicesAreEqual, "\(new.record.last ?? "")")

        // Each story must reach what it is for, or the comparison proves nothing
        let end = new.run.state(1)
        let names = Set(new.run.names(1))
        switch c.story {
        case .firstSync:
            #expect(names.count == 37)
            #expect(end.contains("p3=33") && end.contains("c4a>p5") && end.contains("c11b>p11"))
        case .conflicts:
            #expect(names.isSuperset(of: ["both", "only1", "bothChild", "c0", "c3"]))
            #expect(end.split(separator: " ").contains { $0 == "p1=101" || $0 == "p1=200" })
            #expect(new.run.names(1).filter { $0 == "both" || $0 == "bothChild" }.count == 2, "one object for one identifier")
        case .deletions:
            #expect(!names.contains("p2") && !names.contains("c2"))
            #expect(names.isSuperset(of: ["p4", "p1", "p3", "p5"]))
        case .baselineWithoutAnObject:
            #expect(!names.contains("p5") && !names.contains("c5") && !names.contains("c2"))
            #expect(names.isSuperset(of: ["late", "lateChild", "p2"]))
        }
    }
}
}
