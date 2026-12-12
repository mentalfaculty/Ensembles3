import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// Which devices choose the events for a merge as versions up to 3.1.4 did.
enum FleetMix: String, Sendable, CaseIterable, CustomTestStringConvertible {
    case bothNew, device1Old, device2Old, bothOld
    var testDescription: String { rawValue }
    func isOld(_ device: Int) -> Bool { self == .bothOld || (device == 1 ? self == .device1Old : self == .device2Old) }
}

/// How the app saves around a sync, and whether it keeps its objects in memory.
struct AppHabit: Sendable, CustomTestStringConvertible {
    enum Save: String, Sendable, CaseIterable { case never, afterMerge, beforeSync }
    var save: Save
    var hold: Bool
    var testDescription: String { "save=\(save) hold=\(hold)" }
    static let all: [AppHabit] = Save.allCases.flatMap { save in [true, false].map { AppHabit(save: save, hold: $0) } }
    static let few: [AppHabit] = [AppHabit(save: .never, hold: true), AppHabit(save: .afterMerge, hold: true), AppHabit(save: .beforeSync, hold: false)]
}

/// Set `ENS_FULL_MATRIX=1` to run every combination and every fleet, and to print a `RESULT` line per case.
/// The default set keeps the suite short.
let runsFullFleetMatrix = ProcessInfo.processInfo.environment["ENS_FULL_MATRIX"] == "1"

/// Two devices that sync by turns, with a record of what each sync left behind.
@MainActor
final class FleetRun {
    let stack: SyncTestStack
    let habit: AppHabit
    private var held = [[NSManagedObject]]()
    private(set) var history = [String]()

    init(_ stack: SyncTestStack, fleet: FleetMix, habit: AppHabit) {
        self.stack = stack
        self.habit = habit
        stack.globalIdentifiersBlock = { @Sendable objects in objects.map { $0.value(forKey: "name") as? String ?? "" } }
        use(fleet)
    }

    func use(_ fleet: FleetMix) {
        stack.ensemble1.selectsConcurrentEventsAsUpTo314 = fleet.isOld(1)
        stack.ensemble2.selectsConcurrentEventsAsUpTo314 = fleet.isOld(2)
    }

    func context(_ device: Int) -> NSManagedObjectContext { device == 1 ? stack.context1 : stack.context2 }
    func ensemble(_ device: Int) -> CoreDataEnsemble { device == 1 ? stack.ensemble1 : stack.ensemble2 }

    func sync(_ device: Int, rebase: Bool = false) async throws {
        let context = context(device)
        if habit.save == .beforeSync, context.hasChanges { stack.save(context) }
        if habit.hold {
            held.append(stack.fetchParents(in: context) + stack.fetchChildren(in: context))
        } else {
            context.performAndWait { if !context.hasChanges { context.reset() } }
        }
        if rebase { try await stack.rebaseEnsemble(ensemble(device)) } else { try await stack.syncEnsemble(ensemble(device)) }
        if habit.save == .afterMerge, context.hasChanges { stack.save(context) }
        history.append("d\(device) synced: 1 \(state(1)) 2 \(state(2))")
    }

    func rounds(_ count: Int, first: Int = 1) async throws {
        for round in 0..<count { try await sync((round + first - 1) % 2 + 1) }
    }

    func note(_ text: String) { history.append(text) }

    func parent(_ name: String, _ device: Int) -> NSManagedObject? { stack.fetchParent(named: name, in: context(device)) }

    @discardableResult
    func make(_ name: String, on device: Int, value: Double = 0) -> NSManagedObject {
        let parent = stack.insertParent(name: name, in: context(device))
        parent.setValue(value, forKey: "doubleProperty")
        return parent
    }

    func set(_ name: String, to value: Double, on device: Int) {
        parent(name, device)?.setValue(value, forKey: "doubleProperty")
    }

    func delete(_ names: [String], on device: Int) {
        let context = context(device)
        for object in stack.fetchParents(in: context) + stack.fetchChildren(in: context) where names.contains(object.value(forKey: "name") as? String ?? "") {
            if !object.isDeleted { context.delete(object) }
        }
    }

    func save(_ device: Int) { stack.save(context(device)) }

    func names(_ device: Int) -> [String] {
        let context = context(device)
        return (stack.fetchParents(in: context) + stack.fetchChildren(in: context)).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    /// Every object with its value: a parent with its number, a child with the name of its parent.
    func state(_ device: Int) -> String {
        let context = context(device)
        let parents = stack.fetchParents(in: context).map { "\($0.value(forKey: "name") as? String ?? "?")=\(Int($0.value(forKey: "doubleProperty") as? Double ?? 0))" }
        let children = stack.fetchChildren(in: context).map { "\($0.value(forKey: "name") as? String ?? "?")>\(($0.value(forKey: "parentWithSiblings") as? NSManagedObject)?.value(forKey: "name") as? String ?? "-")" }
        return (parents + children).sorted().joined(separator: " ")
    }

    var devicesAreEqual: Bool { state(1) == state(2) }
    var story: String { history.joined(separator: " | ") }
}

extension SyncTests {

// MARK: - Made on both devices, deleted on one

/// The steps of `MadeOnBothDeletedOnOneTests`, in fleets of old and new devices.
@Suite("MadeOnBothFleet", .serialized)
@MainActor
struct MadeOnBothFleetTests {
    let stack = SyncTestStack()

    /// Device 1 makes "work" and deletes it. Device 2 makes "work" and keeps it. Both before they know of each other.
    private func steps(_ run: FleetRun) async throws {
        try await stack.attachStores()
        try await run.sync(1); try await run.sync(2)
        run.make("other", on: 2); run.save(2)
        run.make("work", on: 2, value: 2); run.save(2)
        run.make("work", on: 1, value: 1); run.save(1)
        run.delete(["work"], on: 1); run.save(1)
        try await run.sync(2)
        run.make("late", on: 2); run.save(2)
        try await run.rounds(8)
    }

    @Test("Device 2 keeps the object it made, and a new device 1 gets it", arguments: FleetMix.allCases, AppHabit.all)
    func madeOnBoth(fleet: FleetMix, habit: AppHabit) async throws {
        let run = FleetRun(stack, fleet: fleet, habit: habit)
        try await steps(run)
        if runsFullFleetMatrix { print("RESULT madeOnBoth \(fleet) \(habit) | equal=\(run.devicesAreEqual) 1 [\(run.state(1))] 2 [\(run.state(2))]") }

        // Device 2 made "work" and never deleted it. No fleet may take it away from device 2. ("work" stays because
        // device 2's insert is the later event in the order of events, not because an insert beats a delete.)
        #expect(run.state(2) == "late=0 other=0 work=2", "\(run.story)")
        if fleet.isOld(1) {
            // Device 1 is the one that replays its old delete alone. As up to 3.1.4, it ends without "work":
            // not worse than a fleet of old devices, and it shows that the switch for the old behaviour works.
            #expect(run.state(1) == "late=0 other=0", "\(run.story)")
        } else {
            #expect(run.state(1) == "late=0 other=0 work=2", "\(run.story)")
        }
    }

    @Test("A fleet that already differs gets no new damage from the update", arguments: ["nothing", "editOn2", "saveOn1", "remakeOn1", "rebaseBy1", "rebaseBy2"], FleetMix.allCases)
    func alreadyDifferent(later: String, updatedTo fleet: FleetMix) async throws {
        let run = FleetRun(stack, fleet: .bothOld, habit: AppHabit(save: .afterMerge, hold: true))
        try await steps(run)
        try #require(!run.names(1).contains("work") && run.names(2).contains("work"), "the old fleet must differ first")

        run.use(fleet)
        run.note("-- updated to \(fleet) --")
        switch later {
        case "editOn2": run.set("work", to: 5, on: 2); run.save(2)
        case "saveOn1": run.make("more", on: 1); run.save(1)
        case "remakeOn1": run.make("work", on: 1, value: 7); run.save(1)
        case "rebaseBy1": try await run.sync(1, rebase: true)
        case "rebaseBy2": try await run.sync(2, rebase: true)
        default: break
        }
        try await run.rounds(8)
        if runsFullFleetMatrix { print("RESULT alreadyDifferent later=\(later) \(fleet) | equal=\(run.devicesAreEqual) 1 [\(run.state(1))] 2 [\(run.state(2))]") }
        // The update does not repair the old difference and does not add to it: the same end in every fleet,
        // also in the fleet that stays old. (If a later change makes a rebase repair device 1, that is good news:
        // change the two rebase cases then.)
        let expected: (one: String, two: String) = switch later {
        case "editOn2": ("late=0 other=0", "late=0 other=0 work=5")
        case "saveOn1": ("late=0 more=0 other=0", "late=0 more=0 other=0 work=2")
        case "remakeOn1": ("late=0 other=0 work=7", "late=0 other=0 work=7")
        default: ("late=0 other=0", "late=0 other=0 work=2")
        }
        #expect(run.state(1) == expected.one && run.state(2) == expected.two, "\(run.story)")
    }
}

// MARK: - Edited on both devices

struct EditedOnBothCase: Sendable, CustomTestStringConvertible {
    var start: String        // copied: both hold the object before attach; joins: device 2 gets it from device 1's baseline
    var firstToSave: Int     // the device whose edit is the older one
    var fleet: FleetMix
    var habit: AppHabit
    var testDescription: String { "start=\(start) firstToSave=\(firstToSave) \(fleet) \(habit)" }
    static let all: [EditedOnBothCase] = ["copied", "joins"].flatMap { start in [1, 2].flatMap { first in
        FleetMix.allCases.flatMap { fleet in (runsFullFleetMatrix ? AppHabit.all : AppHabit.few).map { EditedOnBothCase(start: start, firstToSave: first, fleet: fleet, habit: $0) } }
    } }
}

/// Both devices change the same value of one object before device 1 knows of device 2. Device 2 saves once more
/// after its first sync. An old device 1 then replays its own old change alone and keeps the old value.
@Suite("EditedOnBothFleet", .serialized)
@MainActor
struct EditedOnBothFleetTests {
    let stack = SyncTestStack()

    @Test("Both devices end with the same value", arguments: EditedOnBothCase.all)
    func editedOnBoth(_ c: EditedOnBothCase) async throws {
        let run = FleetRun(stack, fleet: c.fleet, habit: c.habit)
        run.make("x", on: 1); run.save(1)
        if c.start == "copied" {
            run.make("x", on: 2); run.save(2)
            try await stack.attachStores()
        } else {
            try await stack.attachEnsemble(stack.ensemble1)
            try await run.sync(1)
            try await stack.attachEnsemble(stack.ensemble2)
            try await run.sync(2)
            try #require(run.names(2) == ["x"], "device 2 must get the object from the baseline")
        }
        for device in c.firstToSave == 1 ? [1, 2] : [2, 1] {
            run.set("x", to: device == 1 ? 10 : 20, on: device); run.save(device)
        }
        try await run.sync(2)
        run.make("other", on: 2); run.save(2)
        try await run.rounds(8)
        if runsFullFleetMatrix { print("RESULT editedOnBoth \(c) | equal=\(run.devicesAreEqual) 1 [\(run.state(1))] 2 [\(run.state(2))]") }

        if c.start == "joins" {
            // Device 2's change is the later one in the order of events. An old device 1 keeps its own value, as up to 3.1.4.
            #expect(run.state(2) == "other=0 x=20", "\(run.story)")
            #expect(run.state(1) == (c.fleet.isOld(1) ? "other=0 x=10" : "other=0 x=20"), "\(run.story)")
        } else {
            // No device has an early save that the other one's later saves do not know: every fleet ends equal.
            #expect(run.state(1) == run.state(2) && ["other=0 x=10", "other=0 x=20"].contains(run.state(1)), "\(run.story)")
        }
    }

    /// A fleet of old devices that already holds two values for "x": what a later change does, with and without the update.
    @Test("A fleet with two values gets no new damage, and a new change of the value ends the difference",
          arguments: ["nothing", "sameValueOn1", "sameValueOn2", "otherValueOn1", "otherValueOn2"], [FleetMix.bothOld, .bothNew, .device1Old, .device2Old])
    func alreadyDifferent(later: String, updatedTo fleet: FleetMix) async throws {
        let run = FleetRun(stack, fleet: .bothOld, habit: AppHabit(save: .afterMerge, hold: true))
        run.make("x", on: 1); run.save(1)
        try await stack.attachEnsemble(stack.ensemble1)
        try await run.sync(1)
        try await stack.attachEnsemble(stack.ensemble2)
        try await run.sync(2)
        run.set("x", to: 10, on: 1); run.save(1)
        run.set("x", to: 20, on: 2); run.save(2)
        try await run.sync(2)
        run.make("other", on: 2); run.save(2)
        try await run.rounds(8)
        try #require(run.state(1) == "other=0 x=10" && run.state(2) == "other=0 x=20", "the old fleet must differ first: \(run.story)")

        run.use(fleet)
        run.note("-- updated to \(fleet) --")
        switch later {
        case "sameValueOn1": run.set("x", to: 30, on: 1); run.save(1)
        case "sameValueOn2": run.set("x", to: 40, on: 2); run.save(2)
        case "otherValueOn1": run.parent("x", 1)?.setValue(Date(timeIntervalSince1970: 5), forKey: "date"); run.save(1)
        case "otherValueOn2": run.parent("x", 2)?.setValue(Date(timeIntervalSince1970: 5), forKey: "date"); run.save(2)
        default: break
        }
        try await run.rounds(8)
        if runsFullFleetMatrix { print("RESULT staleValue later=\(later) \(fleet) | equal=\(run.devicesAreEqual) 1 [\(run.state(1))] 2 [\(run.state(2))]") }
        // The update does not repair the old difference and does not add to it: the same end in every fleet.
        switch later {
        case "sameValueOn1": #expect(run.state(1) == "other=0 x=30" && run.state(2) == "other=0 x=30", "\(run.story)")
        case "sameValueOn2": #expect(run.state(1) == "other=0 x=40" && run.state(2) == "other=0 x=40", "\(run.story)")
        default: #expect(run.state(1) == "other=0 x=10" && run.state(2) == "other=0 x=20", "\(run.story)")
        }
    }
}

// MARK: - A refresh of many objects on both devices

/// Device 1 is closed when device 2 joins. Device 2 writes a value on every note (an app that refreshes derived values
/// at launch) and a result on ten of them. Device 1 then starts, writes its own values on every note before its
/// first sync, and syncs. Device 2 saves once more before it has merged that.
@Suite("RefreshOnBothFleet", .serialized)
@MainActor
struct RefreshOnBothFleetTests {
    let stack = SyncTestStack()

    @Test("Every note ends with the same value on both devices", arguments: [false, true], [FleetMix.bothNew, .device2Old, .bothOld])
    func refreshOnBoth(bothWriteTheSameValue: Bool, fleet: FleetMix) async throws {
        let count = 40
        let run = FleetRun(stack, fleet: fleet, habit: AppHabit(save: .beforeSync, hold: false))
        func value(_ index: Int, _ device: Int) -> Double? { run.parent("n\(index)", device)?.value(forKey: "doubleProperty") as? Double }
        func refresh(_ device: Int, base: Double) { for index in 0..<count { run.set("n\(index)", to: base + Double(index), on: device) }; run.save(device) }
        func result(_ index: Int, on device: Int) { run.set("n\(index)", to: 900 + Double(index), on: device); run.save(device) }

        for index in 0..<count { run.make("n\(index)", on: 1) }
        run.save(1)
        try await stack.attachEnsemble(stack.ensemble1)
        try await run.sync(1)
        try await stack.attachEnsemble(stack.ensemble2)
        try await run.sync(2)
        try #require(run.names(2).count == count, "device 2 must get the notes from the baseline")
        refresh(2, base: bothWriteTheSameValue ? 100 : 200)
        try await run.sync(2)
        for index in 0..<10 { result(index, on: 2) }
        try await run.sync(2)

        refresh(1, base: 100)
        try await run.sync(1)
        result(20, on: 2)
        try await run.rounds(6, first: 2)

        let different = (0..<count).filter { value($0, 1) != value($0, 2) }
        if fleet.isOld(1) {
            // As up to 3.1.4: device 1 replays its own refresh alone. This shows that the test can fail.
            // Note 20 ends equal: device 2's last save writes it, and that save is in the replayed set after device 1's refresh.
            #expect(different.count == (bothWriteTheSameValue ? 10 : 39), "\(different)")
        } else {
            #expect(different.isEmpty, "notes with two values: \(different)")
            #expect((0..<10).allSatisfy { value($0, 1) == 900 + Double($0) } && value(20, 1) == 920, "a result of device 2 is missing on device 1")
        }
    }
}

// MARK: - A copied library

struct CopiedLibraryCase: Sendable, CustomTestStringConvertible {
    var deleteTiming: String      // beforeFirstSync, afterFirstSync
    var otherEdits: String        // none, twoSavesBeforeFirstSync, saveSyncSave
    var firstToAttach: Int
    var firstToSync: Int
    var fleet: FleetMix
    var habit: AppHabit
    var testDescription: String { "delete=\(deleteTiming) edits=\(otherEdits) attach=\(firstToAttach) sync=\(firstToSync) \(fleet) \(habit)" }

    static let all: [CopiedLibraryCase] = {
        var cases = [CopiedLibraryCase]()
        // These cases end the same with and without the rule, so the fleets of old devices run only in the full matrix.
        let fleets: [FleetMix] = runsFullFleetMatrix ? FleetMix.allCases : [.bothNew]
        for timing in ["beforeFirstSync", "afterFirstSync"] { for edits in ["none", "twoSavesBeforeFirstSync", "saveSyncSave"] {
            for attach in (runsFullFleetMatrix ? [1, 2] : [1]) { for sync in [1, 2] {
                for fleet in fleets { for habit in (runsFullFleetMatrix ? AppHabit.all : AppHabit.few) {
                    cases.append(CopiedLibraryCase(deleteTiming: timing, otherEdits: edits, firstToAttach: attach, firstToSync: sync, fleet: fleet, habit: habit))
                } }
            } }
        } }
        return cases
    }()
}

/// Two devices hold the same library under equal identifiers, and both attach before either has seen the other's
/// data (an app update that turns sync on for every device with its full library). Then device 1 deletes a child,
/// a parent with its child, and a parent without children, and changes a value. Device 2 may change the same objects.
@Suite("CopiedLibraryFleet", .serialized)
@MainActor
struct CopiedLibraryFleetTests {
    let stack = SyncTestStack()

    private func makeLibrary(_ run: FleetRun, on device: Int) {
        let stack1 = run.make("stack1", on: device)
        let stack2 = run.make("stack2", on: device)
        run.make("lone", on: device)
        run.make("kept", on: device)
        for (name, parent) in [("side1", stack1), ("side2", stack1), ("side3", stack2)] {
            stack.insertChild(name: name, in: run.context(device)).setValue(parent, forKey: "parentWithSiblings")
        }
        run.save(device)
    }

    @Test("The deletes stay, and both devices end equal", arguments: CopiedLibraryCase.all)
    func copiedLibrary(_ c: CopiedLibraryCase) async throws {
        let run = FleetRun(stack, fleet: c.fleet, habit: c.habit)
        makeLibrary(run, on: 1)
        makeLibrary(run, on: 2)
        for device in c.firstToAttach == 1 ? [1, 2] : [2, 1] { try await stack.attachEnsemble(run.ensemble(device)) }

        let deleted = ["side1", "side3", "stack2", "lone"]
        func changesOnDevice1() {
            run.delete(deleted, on: 1)
            run.set("kept", to: 10, on: 1)
            run.save(1)
            run.note("d1 deleted \(deleted) and set kept=10")
        }
        func changesOnDevice2() async throws {
            guard c.otherEdits != "none" else { return }
            run.set("lone", to: 1, on: 2); run.set("stack2", to: 1, on: 2); run.set("kept", to: 20, on: 2)
            run.make("other", on: 2)
            run.save(2)
            if c.otherEdits == "saveSyncSave" { try await run.sync(2) }
            run.set("lone", to: 2, on: 2); run.set("stack1", to: 2, on: 2)
            run.make("late", on: 2)
            run.save(2)
            run.note("d2 changed lone, stack2, kept, stack1 and made other, late")
        }

        if c.deleteTiming == "beforeFirstSync" {
            changesOnDevice1()
            try await changesOnDevice2()
        } else {
            try await changesOnDevice2()
            try await run.rounds(4, first: c.firstToSync)
            run.note("-- first common sync done --")
            changesOnDevice1()
        }
        try await run.rounds(8, first: c.firstToSync)

        let back = deleted.filter { run.names(1).contains($0) || run.names(2).contains($0) }
        let mustStay = ["kept", "side2", "stack1"] + (c.otherEdits == "none" ? [] : ["late", "other"])
        let lost = mustStay.filter { !run.names(1).contains($0) || !run.names(2).contains($0) }
        if runsFullFleetMatrix { print("RESULT copiedLibrary \(c) | equal=\(run.devicesAreEqual) back=\(back) lost=\(lost) 1 [\(run.state(1))] 2 [\(run.state(2))]") }
        #expect(back.isEmpty, "a deleted object is there again: \(run.story)")
        #expect(lost.isEmpty, "an object that nobody deleted is gone: \(run.story)")
        #expect(run.devicesAreEqual, "\(run.story)")
    }
}

// MARK: - Sync off, then on, with changes before the first sync

struct BusyReattachCase: Sendable, CustomTestStringConvertible {
    var onReattached: String   // edits, editsSyncEdits, deleteRemake, deleteRemakeSyncLate, changedWhileDetached
    var onOther: String        // delete, deleteRemake, edit, nothing
    var firstToSync: Int
    var fleet: FleetMix
    var habit: AppHabit
    var testDescription: String { "reattached=\(onReattached) other=\(onOther) sync=\(firstToSync) \(fleet) \(habit)" }

    static let all: [BusyReattachCase] = {
        var cases = [BusyReattachCase]()
        // These cases end the same with and without the rule, so the fleets of old devices run only in the full matrix.
        let fleets: [FleetMix] = runsFullFleetMatrix ? FleetMix.allCases : [.bothNew]
        for a in ["edits", "editsSyncEdits", "deleteRemake", "deleteRemakeSyncLate", "changedWhileDetached"] { for b in ["delete", "deleteRemake", "edit", "nothing"] {
            for sync in (runsFullFleetMatrix ? [1, 2] : [1]) { for fleet in fleets {
                for habit in (runsFullFleetMatrix ? AppHabit.all : [AppHabit.few[1]]) {
                    cases.append(BusyReattachCase(onReattached: a, onOther: b, firstToSync: sync, fleet: fleet, habit: habit))
                }
            } }
        } }
        return cases
    }()
}

/// Device 2 detaches and attaches again with its data (a new store identifier). Before its first sync after that,
/// both devices save changes to object "b".
@Suite("BusyReattachFleet", .serialized)
@MainActor
struct BusyReattachFleetTests {
    let stack = SyncTestStack()

    @Test("The devices end equal, and no other object is lost or doubled", arguments: BusyReattachCase.all)
    func busyReattach(_ c: BusyReattachCase) async throws {
        let run = FleetRun(stack, fleet: c.fleet, habit: c.habit)
        try await stack.attachStores()
        for name in ["a", "b", "c", "d"] { run.make(name, on: 1) }
        run.save(1)
        try await stack.syncChanges()
        try await stack.detachEnsemble(stack.ensemble2)
        if c.onReattached == "changedWhileDetached" {
            run.set("b", to: 30, on: 2); run.set("c", to: 30, on: 2); run.make("offline", on: 2); run.save(2)
        }
        try await stack.attachEnsemble(stack.ensemble2)

        switch c.onOther {
        case "delete": run.delete(["b"], on: 1); run.save(1)
        case "deleteRemake": run.delete(["b"], on: 1); run.save(1); run.make("b", on: 1, value: 15); run.save(1)
        case "edit": run.set("b", to: 10, on: 1); run.save(1)
        default: break
        }
        switch c.onReattached {
        case "edits":
            run.make("other", on: 2); run.set("b", to: 21, on: 2); run.save(2)
            run.make("late", on: 2); run.set("b", to: 22, on: 2); run.save(2)
        case "editsSyncEdits":
            run.make("other", on: 2); run.set("b", to: 21, on: 2); run.save(2)
            try await run.sync(2)
            run.make("late", on: 2); run.set("b", to: 22, on: 2); run.save(2)
        case "deleteRemake":
            run.make("other", on: 2); run.save(2)
            run.delete(["b"], on: 2); run.save(2); run.make("b", on: 2, value: 25); run.save(2)
            run.make("late", on: 2); run.save(2)
        case "changedWhileDetached":
            run.make("other", on: 2); run.save(2)
            try await run.sync(2)
            run.make("late", on: 2); run.save(2)
        default:
            run.make("other", on: 2); run.save(2)
            run.delete(["b"], on: 2); run.save(2); run.make("b", on: 2, value: 25); run.save(2)
            try await run.sync(2)
            run.make("late", on: 2); run.save(2)
        }
        try await run.rounds(8, first: c.firstToSync)

        let one = run.names(1), two = run.names(2)
        let lost = ["a", "c", "d", "late", "other"].filter { !one.contains($0) || !two.contains($0) }
        let doubled = Set(one).count != one.count || Set(two).count != two.count
        if runsFullFleetMatrix { print("RESULT busyReattach \(c) | equal=\(run.devicesAreEqual) lost=\(lost) doubled=\(doubled) 1 [\(run.state(1))] 2 [\(run.state(2))]") }
        #expect(lost.isEmpty && !doubled, "\(run.story)")
        #expect(run.devicesAreEqual, "\(run.story)")
    }
}
}
