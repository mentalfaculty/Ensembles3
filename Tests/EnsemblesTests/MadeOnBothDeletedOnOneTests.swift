import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// Both devices make an object under one identifier before they have synced, and device 1 deletes its own again.
/// Device 2 saves once more after its first sync. (Test from a customer report, December 2026.)
///
/// Up to 3.1.4, device 1 then deleted the object in a merge and device 2 kept it: device 1 replayed its own old
/// delete without device 2's later insert (see `RevisionManager.fetchStoreModificationEventsConcurrent`). On 3.1.2
/// and 3.1.3, when device 1 saved after that merge with the object in memory, the save recorded the merged deletion
/// again as its own and device 2 deleted the object too.
///
/// Both of device 2's other saves were needed for it: without "other" both devices ended without "work", without
/// "late" both ended with it. `MadeOnBothFleetTests` runs the same steps in fleets of old and new devices.
@Suite("MadeOnBothDeletedOnOne", .serialized)
@MainActor
struct MadeOnBothDeletedOnOneTests {

    let stack = SyncTestStack()

    private func names(_ context: NSManagedObjectContext) -> [String] {
        stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    @Test("Both devices end with the same objects", arguments: [false, true])
    func madeOnBothDeletedOnOne(devicesSaveAfterEachMerge: Bool) async throws {
        stack.globalIdentifiersBlock = { @Sendable objects in objects.map { $0.value(forKey: "name") as? String ?? "" } }
        try await stack.attachStores()
        for ensemble in [stack.ensemble1, stack.ensemble2] { try await stack.syncEnsemble(ensemble) }

        // Device 2 saves something else first, then makes "work"
        stack.insertParent(name: "other", in: stack.context2)
        stack.save(stack.context2)
        stack.insertParent(name: "work", in: stack.context2)
        stack.save(stack.context2)

        // Device 1 makes "work" too, and deletes it in its next save
        stack.insertParent(name: "work", in: stack.context1)
        stack.save(stack.context1)
        let own = try #require(stack.fetchParents(in: stack.context1).first { $0.value(forKey: "name") as? String == "work" })
        stack.context1.delete(own)
        stack.save(stack.context1)

        // Device 2 syncs, and saves one more change before it syncs again
        try await stack.syncEnsemble(stack.ensemble2)
        stack.insertParent(name: "late", in: stack.context2)
        stack.save(stack.context2)

        // Both keep their objects in memory, as a list on screen or a cache does
        var held = [[NSManagedObject]]()
        var history = [String]()
        for round in 0..<8 {
            let (ensemble, context) = round % 2 == 0 ? (stack.ensemble1, stack.context1) : (stack.ensemble2, stack.context2)
            held.append(stack.fetchParents(in: context))
            try await stack.syncEnsemble(ensemble)
            let pending = context.deletedObjects.count
            if devicesSaveAfterEachMerge { stack.save(context) }
            history.append("device \(round % 2 + 1) synced (\(pending) pending): 1 \(names(stack.context1)), 2 \(names(stack.context2))")
        }
        withExtendedLifetime(held) {}
        #expect(names(stack.context1) == names(stack.context2), "\(history.joined(separator: " | "))")
        #expect(names(stack.context2).contains("work"), "device 2 made it and never deleted it")
    }
}
}
