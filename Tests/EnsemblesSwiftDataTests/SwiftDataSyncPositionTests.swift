import Testing
import Foundation
@_spi(Testing) import Ensembles
import EnsemblesMemory

#if canImport(SwiftData)
import SwiftData
import EnsemblesSwiftData

extension SwiftDataSyncTests {
    @Test("The SwiftData container and ensemble give the answers of the Core Data ensemble")
    func syncPosition() async throws {
        guard #available(macOS 14, iOS 17, tvOS 17, watchOS 10, *) else { return }
        let root = FileManager.default.temporaryDirectory.appending(path: "SwiftDataPositionTest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let container = try #require(SwiftDataEnsembleContainer(
            name: "PositionTest",
            storeURL: root.appending(path: "store.sqlite"),
            modelTypes: [SDItem.self],
            cloudFileSystem: MemoryCloudFileSystem(),
            configuration: EnsembleContainerConfiguration(autoSyncPolicy: .manual, localDataRootDirectoryURL: root)
        ))
        defer { container.ensemble.coreDataEnsemble.dismantle() }
        container.globalIdentifiers = { objects in objects.map { $0.value(forKey: "uniqueID") as! String } }
        #expect(await container.sync())
        container.modelContainer.mainContext.insert(SDItem(title: "a"))
        try container.modelContainer.mainContext.save()

        let own = try #require(container.ensemble.coreDataEnsemble.eventStore.persistentStoreIdentifier)
        let withSaves = SyncPosition(revisions: [own: 1])
        let atMerge = SyncPosition(revisions: [own: 0])
        let beyond = SyncPosition(revisions: [own: 2])

        #expect(try await container.syncPosition() == withSaves)
        #expect(try await container.syncPosition(includingOwnSaves: false) == atMerge)
        #expect(try await container.hasMerged(withSaves))
        #expect(try await container.hasMerged(beyond) == false)

        #expect(try await container.ensemble.syncPosition() == withSaves)
        #expect(try await container.ensemble.syncPosition(includingOwnSaves: false) == atMerge)
        #expect(try await container.ensemble.hasMerged(withSaves))
        #expect(try await container.ensemble.hasMerged(beyond) == false)
    }
}
#endif
