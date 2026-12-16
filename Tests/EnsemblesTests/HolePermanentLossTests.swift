import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// Up to 3.2.0 a full integration removed the objects of events held back by a hole. An app
/// context that held those objects then had them as pending deletions, and the app's next
/// save recorded them as the user's own deletions: after the hole filled, every device had
/// lost them, also the device that made them (this test fails so on source copies of 3.1.0,
/// 3.1.4 and 3.2.0). Without the app's save the objects come back when the hole fills
/// (HoleUpgradeTests.holeFillsAfterFullIntegration also passes on 3.2.0), so the save is
/// what makes the loss permanent.
/// Device 2 merges across the hole with the old scan, as a 3.2.0 device does after a rebase.
@Suite("HolePermanentLoss", .serialized)
@MainActor
struct HolePermanentLossTests {
    let stack = SyncTestStack()

    private var eventsDirectory: URL {
        URL(fileURLWithPath: stack.cloudRootDir).appendingPathComponent("com.ensembles.synctest/events")
    }

    private func names(_ context: NSManagedObjectContext) -> [String] {
        context.reset()
        return stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    @Test("The app holds objects of held-back events (1: and edits one; 2: and saves during the merge), a full integration runs, the app saves, the hole fills: no device loses them", arguments: [0, 1, 2])
    func appSavesAfterFullIntegration(mode: Int) async throws {
        try await stack.attachStores()
        stack.ensemble2.eventStore.scansForHolesAsUpTo320 = true
        try await stack.syncChanges()
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: eventsDirectory.path))
        for name in ["a", "b", "c"] {
            stack.insertParent(name: name, in: stack.context1)
            stack.save(stack.context1)
        }
        try await stack.syncEnsemble(stack.ensemble1)
        func revision(_ name: String) -> Int { Int(name.split(separator: ".")[0].split(separator: "_").last!)! }
        let new = Set(try FileManager.default.contentsOfDirectory(atPath: eventsDirectory.path)).subtracting(before).sorted { revision($0) < revision($1) }
        let home = eventsDirectory.appendingPathComponent(new[0])
        let hidden = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent(new[0])
        try FileManager.default.moveItem(at: home, to: hidden)

        try await stack.syncEnsemble(stack.ensemble2)
        try await stack.rebaseEnsemble(stack.ensemble2)
        try await stack.syncEnsemble(stack.ensemble2)
        stack.insertParent(name: "x", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2)
        #expect(names(stack.context2) == ["b", "c", "x"])

        // The app holds the objects (mode 0), also edits one first (mode 1), or edits one and
        // saves inside the merge's delegate call (mode 2). On 3.2.0 that call comes with the
        // removed objects pending in the app context; with the fix the full integration may
        // change nothing and not save, and then the call does not come.
        let held = stack.fetchParents(in: stack.context2)
        nonisolated(unsafe) var mergeCallRan = false
        nonisolated(unsafe) var mergeCallSaved = false
        if mode == 1 { held.first { $0.value(forKey: "name") as? String == "b" }?.setValue(7.0, forKey: "doubleProperty") }
        if mode == 2 {
            stack.didMergeBlock = { [stack] _ in
                stack.context2.performAndWait {
                    held.first { $0.value(forKey: "name") as? String == "c" }?.setValue(8.0, forKey: "doubleProperty")
                    mergeCallRan = true
                    mergeCallSaved = (try? stack.context2.save()) != nil
                }
            }
        }

        stack.ensemble2.eventStore.needsFullIntegration = true
        try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2)
        stack.didMergeBlock = nil
        #expect(!stack.ensemble2.eventStore.needsFullIntegration)
        #expect(stack.context2.deletedObjects.isEmpty)

        stack.insertParent(name: "y", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncChanges()

        // Device 1 uploads a missing file again at its sync, so it may be back already.
        if !FileManager.default.fileExists(atPath: home.path) { try FileManager.default.moveItem(at: hidden, to: home) }
        try await stack.syncChanges()
        try await stack.syncChanges()
        withExtendedLifetime(held) {}
        #expect(names(stack.context1) == ["a", "b", "c", "x", "y"])
        #expect(names(stack.context2) == ["a", "b", "c", "x", "y"])
        if mode == 2 && mergeCallRan {
            #expect(mergeCallSaved)
            #expect(stack.fetchParent(named: "c", in: stack.context1)?.value(forKey: "doubleProperty") as? Double == 8)
            #expect(stack.fetchParent(named: "c", in: stack.context2)?.value(forKey: "doubleProperty") as? Double == 8)
        }
    }
}
}
