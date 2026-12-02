import Testing
import Foundation
@_spi(Testing) import Ensembles

// The mandatory-event registry in store-metadata.plist is how the next launch
// learns that an app save was cut off before its capture reached disk. A save
// capture registers and deregisters entries on the app's saving thread while the
// operation queue saves the same file (needsFullIntegration, flush). Those saves
// read the registry without its lock, and two saves could write their snapshots
// in the wrong order, so an older copy overwrote a newer registration.
@Suite("StoreMetadataConcurrency", .serialized)
struct StoreMetadataConcurrencyTests {

    let root: String

    init() throws {
        root = NSTemporaryDirectory() + "StoreMetadataConcurrency_\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    private func makeStore() throws -> EventStore {
        let store = try #require(EventStore(ensembleIdentifier: "test", pathToEventDataRootDirectory: root))
        try store.prepareNewEventStore()
        return store
    }

    private func registryOnDisk() throws -> [String] {
        let reopened = try #require(EventStore(ensembleIdentifier: "test", pathToEventDataRootDirectory: root))
        defer { reopened.dismantle() }
        return reopened.incompleteMandatoryEventIdentifiers.sorted()
    }

    @Test("A registration made while another thread saves the metadata is not overwritten by that save")
    func registrationIsNotLostToAConcurrentSave() throws {
        let store = try makeStore()
        defer { store.dismantle(); try? FileManager.default.removeItem(atPath: root) }
        let registered = DispatchSemaphore(value: 0)

        // In the gap between the operation queue's save reading the metadata and
        // writing the file, a capture on another thread registers its save.
        store.beforeStoreMetadataWriteForTesting = {
            store.beforeStoreMetadataWriteForTesting = nil
            Thread {
                store.registerIncompleteMandatoryEventIdentifier("cut-off-save")
                registered.signal()
            }.start()
            // Before the fix the registration completes here and the stale write
            // follows; after it, the capture waits for the lock and this times out.
            _ = registered.wait(timeout: .now() + 0.3)
        }
        store.needsFullIntegration = true
        // Wait for the capture thread in both cases (it signals once).
        _ = registered.wait(timeout: .now() + 5)

        #expect(store.incompleteMandatoryEventIdentifiers == ["cut-off-save"])
        #expect(try registryOnDisk() == ["cut-off-save"], "the registration is missing from store-metadata.plist")
    }

    @Test("Registry changes and metadata saves from two threads leave the file matching memory")
    func concurrentRegistryAndSavesStayConsistent() throws {
        let store = try makeStore()
        defer { store.dismantle(); try? FileManager.default.removeItem(atPath: root) }

        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            for i in 0..<300 {
                if worker == 0 {
                    let id = "save-\(i)"
                    store.registerIncompleteMandatoryEventIdentifier(id)
                    store.deregisterIncompleteMandatoryEventIdentifier(id)
                } else {
                    store.needsFullIntegration = (i % 2 == 0)
                }
            }
        }
        store.registerIncompleteMandatoryEventIdentifier("last")

        #expect(store.incompleteMandatoryEventIdentifiers == ["last"])
        #expect(try registryOnDisk() == ["last"])
    }
}
