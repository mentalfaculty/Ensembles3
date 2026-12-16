import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// A device that merged across a hole while it ran 3.2.0 or older. Its own later events
/// depend on the events behind the hole. A full integration sees the hole (also on 3.2.0:
/// the baseline in its input names the revision before the hole), holds those events back,
/// and up to now removed their objects until the hole filled. Drew's rule (2026-12-16,
/// choice A): a full integration keeps the objects that held-back events made or changed;
/// nothing the user saw goes away while the hole is open.
@Suite("HoleUpgrade", .serialized)
@MainActor
struct HoleUpgradeTests {
    let stack = SyncTestStack()

    private var eventsDirectory: URL {
        URL(fileURLWithPath: stack.cloudRootDir).appendingPathComponent("com.ensembles.synctest/events")
    }

    private func eventFiles() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: eventsDirectory.path))
    }

    private func names(_ context: NSManagedObjectContext) -> [String] {
        context.reset()
        return stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    /// Device 1 makes `saves` (each one save) and uploads them; the file of the first is
    /// moved out of the cloud. Device 2 runs as 3.2.0 did: after one rebase it merges the
    /// later saves across the hole, then saves "x". Returns where the hidden file is and
    /// where it belongs.
    private func oldDeviceMergesAcrossTheHole(_ saves: [() -> Void]) async throws -> (hidden: URL, home: URL) {
        let before = try eventFiles()
        for save in saves {
            save()
            stack.save(stack.context1)
        }
        try await stack.syncEnsemble(stack.ensemble1)
        func revision(_ name: String) -> Int { Int(name.split(separator: ".")[0].split(separator: "_").last!)! }
        let new = try eventFiles().subtracting(before).sorted { revision($0) < revision($1) }
        let home = eventsDirectory.appendingPathComponent(new[0])
        let hidden = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent(new[0])
        try FileManager.default.moveItem(at: home, to: hidden)

        stack.ensemble2.eventStore.scansForHolesAsUpTo320 = true
        try await stack.syncEnsemble(stack.ensemble2)
        try await stack.rebaseEnsemble(stack.ensemble2)
        try await stack.syncEnsemble(stack.ensemble2)
        stack.insertParent(name: "x", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2)
        return (hidden, home)
    }

    /// Device 1 saves "a", "b" and "c"; "a" is the hole.
    private func threeInserts() async throws -> (hidden: URL, home: URL) {
        try await stack.attachStores()
        try await stack.syncChanges()
        let saves = ["a", "b", "c"].map { name in { () -> Void in _ = self.stack.insertParent(name: name, in: self.stack.context1) } }
        return try await oldDeviceMergesAcrossTheHole(saves)
    }

    private func fullIntegrationOnDevice2(asUpdated updated: Bool) async throws {
        if updated { stack.ensemble2.eventStore.scansForHolesAsUpTo320 = false }
        stack.ensemble2.eventStore.needsFullIntegration = true
        try await stack.syncEnsembleAndSuppressRebase(stack.ensemble2)
        // The merge completed as a full integration: it clears the flag at its end.
        #expect(!stack.ensemble2.eventStore.needsFullIntegration)
    }

    @Test("A full integration keeps the objects of events held back by a hole, with the scan of 3.2.0 (false) and of 3.2.1 (true)", arguments: [false, true])
    func fullIntegrationKeepsHeldBackObjects(updated: Bool) async throws {
        _ = try await threeInserts()
        #expect(names(stack.context2) == ["b", "c", "x"])

        try await fullIntegrationOnDevice2(asUpdated: updated)
        #expect(names(stack.context2) == ["b", "c", "x"])
    }

    @Test("After the full integration the hole fills: both devices end with every object")
    func holeFillsAfterFullIntegration() async throws {
        let (hidden, home) = try await threeInserts()
        try await fullIntegrationOnDevice2(asUpdated: true)

        try FileManager.default.moveItem(at: hidden, to: home)
        try await stack.syncChanges()
        try await stack.syncChanges()
        #expect(names(stack.context1) == ["a", "b", "c", "x"])
        #expect(names(stack.context2) == ["a", "b", "c", "x"])
    }
}
}
