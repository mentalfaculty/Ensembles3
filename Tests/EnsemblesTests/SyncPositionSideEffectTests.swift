import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// Reading the position writes nothing: not to the cloud, and not to the event store.
extension SyncTests {
@Suite("SyncPositionSideEffect", .serialized) @MainActor struct SyncPositionSideEffectTests {

    /// The number of events of each type, the number of rows of each table, and the keys of the
    /// metadata file. Two runs can be compared by these, but not by rows: identifiers and times differ.
    private func contents(of ensemble: CoreDataEnsemble, root: String) throws -> String {
        let store = ensemble.eventStore
        let database = try #require(store.database)
        let types = try database.query("SELECT type, COUNT(*) FROM events GROUP BY type ORDER BY type")
            .map { "\($0[0].intValue ?? -1):\($0[1].intValue ?? -1)" }
        let tables = try database.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").compactMap { $0[0].textValue }
        #expect(tables.contains("events") && tables.contains("revisions"))
        let rows = try tables.map { "\($0):\(try database.query("SELECT COUNT(*) FROM \"\($0)\"")[0][0].intValue ?? -1)" }
        let file = root + "/" + store.ensembleIdentifier + "/store-metadata.plist"
        let metadata = try #require(NSDictionary(contentsOfFile: file) as? [String: Any])
        return "types \(types), rows \(rows), metadata \(metadata.keys.sorted())"
    }

    /// Every row of every table, and the metadata file.
    private func dump(of ensemble: CoreDataEnsemble, root: String) throws -> [String: [String]] {
        let database = try #require(ensemble.eventStore.database)
        var result = ["metadata": [try Data(contentsOf: URL(fileURLWithPath: root + "/" + ensemble.eventStore.ensembleIdentifier + "/store-metadata.plist")).base64EncodedString()]]
        for table in try database.query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap({ $0[0].textValue }) {
            result[table] = try database.query("SELECT * FROM \"\(table)\"").map { row in
                row.map { if case .blob(let data) = $0 { data.base64EncodedString() } else { "\($0)" } }.joined(separator: "|")
            }.sorted()
        }
        return result
    }

    private func run(_ mode: CompatibilityMode, reading: Bool) async throws -> (cloud: [String], stores: [String], positions: Int, merged: Int) {
        let scenario = CloudFilesScenario(mode)
        let stack = scenario.stack
        let devices = [(stack.ensemble1, stack.eventDataRoot1), (stack.ensemble2, stack.eventDataRoot2)]
        var stores: [String] = []
        var positions: [SyncPosition] = []
        var merged = 0
        scenario.afterStep = {
            if reading {
                let attached = devices.filter { $0.0.isAttached }
                let before = try attached.map { try self.dump(of: $0.0, root: $0.1) }
                for (ensemble, _) in devices {
                    for includingOwnSaves in [true, false] {
                        // Refused in some steps, such as before the first merge of a baseline.
                        if let position = try? await ensemble.syncPosition(includingOwnSaves: includingOwnSaves) { positions.append(position) }
                    }
                }
                for (ensemble, _) in devices where ensemble.isAttached {
                    for position in positions.suffix(4) where try await ensemble.hasMerged(position) { merged += 1 }
                }
                #expect(before.allSatisfy { !$0["events", default: []].isEmpty })
                #expect(try attached.map { try self.dump(of: $0.0, root: $0.1) } == before)
            }
            for (ensemble, root) in devices where ensemble.isAttached {
                stores.append(try self.contents(of: ensemble, root: root))
            }
        }
        try await scenario.run()
        return (scenario.record, stores, positions.count, merged)
    }

    @Test("Reading the position after every step changes no cloud file and no row of an event store", arguments: [CompatibilityMode.ensembles3, .ensembles2Compatible])
    func readingChangesNothing(mode: CompatibilityMode) async throws {
        let plain = try await run(mode, reading: false)
        let read = try await run(mode, reading: true)

        #expect(plain.positions == 0)
        #expect(read.positions > 40 && read.merged > 40, "the calls did not work: \(read.positions) \(read.merged)")
        #expect(read.cloud == plain.cloud)
        // Two devices after each step, only one after the first.
        #expect(plain.stores.count == 2 * plain.cloud.count - 1)
        #expect(read.stores == plain.stores)
    }
}
}
