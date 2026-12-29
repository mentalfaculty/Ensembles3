import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// One fixed run of two devices, and the cloud files after each of its steps. It has no
/// random part: every sync either suppresses or forces the rebase.
///
/// Only API of release 3.2.4, so that this file also compiles there. The expected list below
/// passes on that release: after an update, the same edits give the same number of files with the
/// same names, apart from the identifiers in them. What is in the files is not compared.
@MainActor
final class CloudFilesScenario {
    let stack = SyncTestStack()
    /// Called after each step, before the next one.
    var afterStep: (() async throws -> Void)?
    private(set) var record: [String] = []

    init(_ mode: CompatibilityMode) {
        stack.ensemble1.compatibilityMode = mode
        stack.ensemble2.compatibilityMode = mode
    }

    func run() async throws {
        let (a, b) = (stack.ensemble1, stack.ensemble2)
        let (contextA, contextB) = (stack.context1, stack.context2)

        try save("a0", in: contextA)
        try save("a1", dataSize: 12_000, in: contextA)
        try save("b0", in: contextB)
        try await step("attach A") { try await a.attachPersistentStore() }
        try await step("attach B") { try await b.attachPersistentStore() }
        try await step("sync A") { try await self.sync(a) }
        try await step("sync B") { try await self.sync(b) }
        try await step("sync A") { try await self.sync(a) }

        try save("a2", in: contextA)
        try save("a3", in: contextA)
        try await step("A saved twice, sync A") { try await self.sync(a) }
        try save("b1", dataSize: 20_000, in: contextB)
        try await step("B saved a large value, sync B") { try await self.sync(b) }
        try await step("sync A") { try await self.sync(a) }

        contextA.delete(try #require(stack.fetchParent(named: "a1", in: contextA)))
        stack.save(contextA)
        try await step("A deleted, sync A") { try await self.sync(a) }
        try await step("sync B") { try await self.sync(b) }

        for i in 0..<6 {
            try save("many\(i)", in: contextA)
            try #require(stack.fetchParent(named: "a0", in: contextA)).setValue(Double(i), forKey: "doubleProperty")
            stack.save(contextA)
        }
        try await step("A saved 12 times, sync A") { try await self.sync(a) }
        try await step("sync B") { try await self.sync(b) }
        try await step("rebase A") { try await a.sync(options: .forceRebase) }
        try await step("sync B") { try await self.sync(b) }
        try await step("sync A") { try await self.sync(a) }

        try save("b2", in: contextB)
        try await step("B saved, sync B") { try await self.sync(b) }
        try await step("sync A") { try await self.sync(a) }
        try await step("sync B") { try await self.sync(b) }

        let all = Set(["a0", "a2", "a3", "b0", "b1", "b2"] + (0..<6).map { "many\($0)" })
        for context in [contextA, contextB] {
            #expect(Set(stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }) == all)
        }
    }

    private func sync(_ ensemble: CoreDataEnsemble) async throws {
        try await stack.syncEnsembleAndSuppressRebase(ensemble)
    }

    private func save(_ name: String, dataSize: Int = 0, in context: NSManagedObjectContext) throws {
        let parent = stack.insertParent(name: name, in: context)
        if dataSize > 0 { parent.setValue(Data(name.utf8) + Data(repeating: 7, count: dataSize), forKey: "data") }
        stack.save(context)
    }

    private func step(_ name: String, _ body: () async throws -> Void) async throws {
        try await body()
        record.append("\(name) | \(cloudFiles())")
        try await afterStep?()
    }

    /// The names of the event files are `count_store_revision`, those of the baselines
    /// `count_identifier_store`. The store becomes A or B, the identifier goes.
    private func cloudFiles() -> String {
        func names(_ folder: String) -> [String] {
            let path = stack.cloudRootDir + "/" + stack.ensembleIdentifier + "/" + folder
            return (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        }
        func list(_ folder: String, _ short: ([String]) -> [String]) -> String {
            let files = names(folder).map { name -> (Int, String) in
                let (base, type) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
                let parts = base.components(separatedBy: "_")
                return (Int(parts[0]) ?? -1, short(parts).joined(separator: "_") + (type == "cdeevent" ? "" : "." + type))
            }
            let sorted = files.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.1)
            return "\(folder) \(files.count)" + (sorted.isEmpty ? "" : " [" + sorted.joined(separator: " ") + "]")
        }
        let events = list("events") { parts in parts.enumerated().map { $0.offset == 1 ? store($0.element) : $0.element } }
        let baselines = list("baselines") { parts in [parts[0]] + parts.dropFirst(3) }
        return "\(baselines), \(events), data \(names("data").count), stores \(names("stores").count)"
    }

    private func store(_ identifier: String) -> String {
        switch identifier {
        case stack.ensemble1.eventStore.persistentStoreIdentifier: "A"
        case stack.ensemble2.eventStore.persistentStoreIdentifier: "B"
        default: "?"
        }
    }
}

extension SyncTests {
@Suite("CloudFilesUnchanged", .serialized) @MainActor struct CloudFilesUnchangedTests {
    /// Do not change a line to make the test pass: a difference means that apps in the field and
    /// the new release write other files, or name them in another way.
    static let expected: [String] = [
        "attach A | baselines 0, events 0, data 0, stores 1",
        "attach B | baselines 0, events 0, data 0, stores 2",
        "sync A | baselines 1 [0], events 0, data 1, stores 2",
        "sync B | baselines 1 [0], events 1 [1_B_1], data 1, stores 2",
        "sync A | baselines 1 [0], events 2 [1_B_1 2_A_1], data 1, stores 2",
        "A saved twice, sync A | baselines 1 [0], events 4 [1_B_1 2_A_1 3_A_2 4_A_3], data 1, stores 2",
        "B saved a large value, sync B | baselines 1 [0], events 6 [1_B_1 2_A_1 2_B_2 3_A_2 4_A_3 5_B_3], data 2, stores 2",
        "sync A | baselines 1 [0], events 7 [1_B_1 2_A_1 2_B_2 3_A_2 4_A_3 5_B_3 6_A_4], data 2, stores 2",
        "A deleted, sync A | baselines 1 [0], events 8 [1_B_1 2_A_1 2_B_2 3_A_2 4_A_3 5_B_3 6_A_4 7_A_5], data 2, stores 2",
        "sync B | baselines 1 [0], events 9 [1_B_1 2_A_1 2_B_2 3_A_2 4_A_3 5_B_3 6_A_4 7_A_5 8_B_4], data 2, stores 2",
        "A saved 12 times, sync A | baselines 1 [0], events 21 [1_B_1 2_A_1 2_B_2 3_A_2 4_A_3 5_B_3 6_A_4 7_A_5 8_A_6 8_B_4 9_A_7 10_A_8 11_A_9 12_A_10 13_A_11 14_A_12 15_A_13 16_A_14 17_A_15 18_A_16 19_A_17], data 2, stores 2",
        "sync B | baselines 1 [0], events 22 [1_B_1 2_A_1 2_B_2 3_A_2 4_A_3 5_B_3 6_A_4 7_A_5 8_A_6 8_B_4 9_A_7 10_A_8 11_A_9 12_A_10 13_A_11 14_A_12 15_A_13 16_A_14 17_A_15 18_A_16 19_A_17 20_B_5], data 2, stores 2",
        "rebase A | baselines 1 [18], events 2 [19_A_17 20_B_5], data 1, stores 2",
        "sync B | baselines 1 [18], events 2 [19_A_17 20_B_5], data 1, stores 2",
        "sync A | baselines 1 [18], events 2 [19_A_17 20_B_5], data 1, stores 2",
        "B saved, sync B | baselines 1 [18], events 3 [19_A_17 20_B_5 21_B_6], data 1, stores 2",
        "sync A | baselines 1 [18], events 4 [19_A_17 20_B_5 21_B_6 22_A_18], data 1, stores 2",
        "sync B | baselines 1 [18], events 5 [19_A_17 20_B_5 21_B_6 22_A_18 23_B_7], data 1, stores 2",
    ]

    @Test("The number and names of the cloud files after each step are those of release 3.2.4", arguments: [CompatibilityMode.ensembles3, .ensembles2Compatible])
    func sameFilesAsReleased(mode: CompatibilityMode) async throws {
        let scenario = CloudFilesScenario(mode)
        try await scenario.run()
        #expect(scenario.record.count == Self.expected.count)
        for (index, line) in scenario.record.enumerated() {
            let expected = index < Self.expected.count ? Self.expected[index] : "nothing"
            #expect(line == expected, "\(mode), step \(index + 1)")
        }
    }
}
}
