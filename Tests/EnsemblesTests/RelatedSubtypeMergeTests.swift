import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// Links to objects of a subtype. A relationship names a parent entity, but the object can be
/// of any subentity, so a merge looks an identifier up in each of them and takes an exact
/// entity match only. These pin the result whatever way the merge reads the linked objects.
@Suite("RelatedSubtypeMerge", .serialized)
@MainActor
struct RelatedSubtypeMergeTests {

    /// Batch sizes that mix entities with and without one, in both directions.
    nonisolated static let batchSizes: [[String: Int]] = [
        [:],
        ["Parent": 2],
        ["DerivedParent": 2],
        ["Child": 2],
        ["DerivedChild": 2],
        ["Parent": 1, "DerivedParent": 3, "Child": 2, "DerivedChild": 1],
    ]

    static let payload = Data(repeating: 7, count: 20_000)

    private func insert(_ entity: String, _ name: String, in stack: SyncTestStack) -> NSManagedObject {
        let object = stack.insertObject(entity: entity, name: name, in: stack.context1)
        if entity.hasSuffix("Parent") { object.setValue(Self.payload, forKey: "data") }
        return object
    }

    /// Every parent and child of a store: the entity, the data and each link, by name.
    private func contents(of context: NSManagedObjectContext, ordered: Bool = true) throws -> [String] {
        context.reset()
        func label(_ value: Any?) -> String {
            guard let object = value as? NSManagedObject else { return "-" }
            return "\(object.entity.name!):\(object.value(forKey: "name") as? String ?? "?")"
        }
        var lines: [String] = []
        for root in ["Parent", "Child"] {
            for object in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: root)) {
                var line = label(object)
                if root == "Parent" { line += " data=\((object.value(forKey: "data") as? Data)?.count ?? -1)" }
                for (name, relationship) in object.entity.relationshipsByName.sorted(by: { $0.key < $1.key }) {
                    if relationship.isOrdered {
                        let names = (object.value(forKey: name) as! NSOrderedSet).array.map { label($0) }
                        line += " \(name)=\(ordered ? names : names.sorted())"
                    } else if relationship.isToMany {
                        line += " \(name)=\((object.value(forKey: name) as! Set<NSManagedObject>).map { label($0) }.sorted())"
                    } else {
                        line += " \(name)=\(label(object.value(forKey: name)))"
                    }
                }
                lines.append(line)
            }
        }
        return lines.sorted()
    }

    /// Parents and children of both types, linked across the types in every kind of link.
    private func insertGraph(in stack: SyncTestStack) {
        let parents = (0..<6).map { insert($0 % 2 == 0 ? "Parent" : "DerivedParent", "p\($0)", in: stack) }
        for i in 0..<12 {
            let child = insert(i % 3 == 0 ? "Child" : "DerivedChild", "c\(i)", in: stack)
            child.setValue(parents[i % 6], forKey: "parentWithSiblings")
            if i < 6 { child.setValue(parents[5 - i], forKey: "parent") }
            child.setValue(Set([parents[i % 6], parents[(i + 1) % 6]]), forKey: "testFriends")
            child.setValue(parents[i % 2], forKey: "orderedParent")
            if child.entity.name == "DerivedChild" { child.setValue(parents[1 + 2 * (i % 3)], forKey: "derivedParent") }
        }
        parents[0].setValue(Set([parents[1], parents[2]]), forKey: "relatedParents")
        stack.save(stack.context1)
    }

    @Test("Links between types arrive the same, whatever entities have a batch size", arguments: batchSizes)
    func linksArrive(batchSizes: [String: Int]) async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSizes)
        try await stack.attachStores()
        insertGraph(in: stack)
        try await stack.syncChanges()

        let expected = try contents(of: stack.context1)
        #expect(expected.count == 18)
        #expect(try contents(of: stack.context2) == expected)

        // Change links only: move, remove, and delete a linked object.
        func find(_ name: String) -> NSManagedObject {
            stack.fetchObjects(entity: name.hasPrefix("p") ? "Parent" : "Child", in: stack.context1).first { $0.value(forKey: "name") as? String == name }!
        }
        find("c1").setValue(find("p4"), forKey: "parentWithSiblings")
        find("c2").setValue(nil, forKey: "parentWithSiblings")
        find("c4").setValue(Set([find("p5")]), forKey: "testFriends")
        let ordered = find("p1").mutableOrderedSetValue(forKey: "orderedChildren")
        ordered.moveObjects(at: IndexSet(integer: 0), to: ordered.count - 1)
        stack.context1.delete(find("p3"))
        stack.save(stack.context1)
        try await stack.syncChanges()

        let changed = try contents(of: stack.context1)
        #expect(changed != expected)
        #expect(try contents(of: stack.context2) == changed)
    }

    @Test("Merging everything again changes nothing", arguments: batchSizes)
    func mergingAgainChangesNothing(batchSizes: [String: Int]) async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSizes)
        try await stack.attachStores()
        insertGraph(in: stack)
        try await stack.syncChanges()
        let expected = try contents(of: stack.context1)

        var merges = 0
        stack.didMergeBlock = { _ in merges += 1 }
        stack.ensemble2.eventStore.needsFullIntegration = true
        try await stack.syncEnsemble(stack.ensemble2)

        #expect(!stack.ensemble2.eventStore.needsFullIntegration)
        #expect(merges == 0)
        #expect(try contents(of: stack.context2) == expected)
    }

    @Test("A link to an object of a subtype, when the parent type has an object with the same identifier")
    func sameIdentifierInTwoTypes() async throws {
        let stack = SyncTestStack(rootDirectory: nil)
        try await stack.attachStores()
        _ = insert("Parent", "same", in: stack)
        let derived = insert("DerivedParent", "same", in: stack)
        insert("Child", "c", in: stack).setValue(derived, forKey: "parentWithSiblings")
        insert("DerivedChild", "d", in: stack).setValue(derived, forKey: "derivedParent")
        stack.save(stack.context1)
        try await stack.syncChanges()

        let expected = try contents(of: stack.context1)
        #expect(expected.count == 4)
        #expect(try contents(of: stack.context2) == expected)
    }

    /// The point of the change. Runs on a copy of device 2's store, so that the save here
    /// is not a save of the app.
    @Test("A linked object stays a fault when its link is there, and is loaded when the link is new")
    func linkedObjectsStayFaults() async throws {
        let stack = SyncTestStack(rootDirectory: nil)
        try await stack.attachStores()
        insertGraph(in: stack)
        try await stack.syncChanges()
        let expected = try contents(of: stack.context2, ordered: false)

        let copyURL = URL(fileURLWithPath: stack.testRootDirectory).appendingPathComponent("copy/store2.sql")
        try FileManager.default.createDirectory(at: copyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        for suffix in ["", "-wal"] {
            let source = URL(fileURLWithPath: stack.testStoreURL2.path + suffix)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: URL(fileURLWithPath: copyURL.path + suffix))
            }
        }
        let eventStore = stack.ensemble2.eventStore
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        // A context holds unchanged objects weakly. Keep them, or the counts below see none.
        context.retainsRegisteredObjects = true
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: stack.model2)
        context.persistentStoreCoordinator = coordinator
        let copy = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: copyURL, options: nil)
        defer {
            context.performAndWait { context.reset() }
            try? coordinator.remove(copy)
        }
        /// The store's contents, read in the test context, which is left empty.
        func copyContents() throws -> [String] {
            try context.performAndWait {
                defer { context.reset() }
                return try contents(of: context, ordered: false)
            }
        }
        #expect(try copyContents() == expected)

        let events = try eventStore.fetchNonBaselineEvents() + eventStore.fetchBaselineEvents()
        let changes = try events.flatMap { try eventStore.fetchObjectChanges(eventId: $0.id) }.filter { $0.nameOfEntity.hasSuffix("Child") }
        #expect(changes.count == 12)
        let entities = stack.model2.entitiesByName
        let links = [entities["Child"]!, entities["DerivedChild"]!].flatMap { $0.relationshipsByName.values }
        func makeStage() -> UpdateStage {
            let stage = UpdateStage(eventBuilder: EventBuilder(eventStore: eventStore), objectChangeIDs: changes.map(\.id), managedObjectContext: context, batchSize: 0)
            stage.relationshipsToUpdate = links
            return stage
        }
        func loadedParents() -> Int {
            context.performAndWait { context.registeredObjects.filter { $0.entity.name!.hasSuffix("Parent") && !$0.isFault }.count }
        }

        // The fetch: changed objects loaded, linked objects not, each of its exact entity.
        let objects = try makeStage().fetchObjectsByGlobalIdStringByEntityName(forChanges: changes, relationshipsToInclude: links)
        context.performAndWait {
            for entity in ["Child", "DerivedChild", "Parent", "DerivedParent"] {
                let found = objects[entity].map { Array($0.values) } ?? []
                #expect(found.count == ["Child": 4, "DerivedChild": 8, "Parent": 3, "DerivedParent": 3][entity])
                #expect(found.allSatisfy { $0.entity.name == entity })
                #expect(found.allSatisfy { $0.isFault == entity.hasSuffix("Parent") }, "\(entity)")
            }
            context.reset()
        }

        // The links are in the store already: applying them loads no parent and changes nothing.
        #expect(try makeStage().applyNextBatchOfChanges())
        #expect(loadedParents() == 0)
        #expect(context.performAndWait { !context.hasChanges })

        // Remove every link of the children, then apply again: Core Data loads the parents
        // whose side of a link changes, and the links are back.
        try context.performAndWait {
            for child in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Child")) {
                for (name, relationship) in child.entity.relationshipsByName {
                    if relationship.isToMany { child.mutableSetValue(forKey: name).removeAllObjects() } else { child.setValue(nil, forKey: name) }
                }
            }
            try context.save()
        }
        #expect(try copyContents() != expected)
        #expect(loadedParents() == 0)
        #expect(try makeStage().applyNextBatchOfChanges())
        #expect(loadedParents() == 6)
        try context.performAndWait { try context.save() }
        #expect(try copyContents() == expected)
    }
}
}
