import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

/// `MergeObjectLookup` finds the same objects as the fetch that merges used up to 3.1.5, in a
/// context that holds every kind of object a merge can meet: saved, loaded, changed, deleted,
/// deleted by a cascade, made and not saved, made and deleted again, gone from the store,
/// changed and then gone from the store, and objects of a subentity and of another entity.
///
/// Each lookup runs in a store and a context of its own, built the same way each time, so
/// that one lookup cannot prepare the context for the next one.
///
/// The old fetch is asked with the IDs of its own entity only, as a merge asks. With an ID of
/// another entity Core Data matches by row number (seen on macOS 27.2): six Child IDs gave a
/// Parent. The lookup ignores such IDs, so it is also asked with every ID, and must give the
/// same.
@Suite("MergeObjectLookup")
struct MergeObjectLookupTests {

    // MARK: - The context

    /// Every object by name. The entity is the part before the colon.
    static let allNames = [
        "Parent:saved-untouched", "Parent:saved-registered", "Parent:saved-loaded", "Parent:saved-changed",
        "Parent:saved-deleted", "Parent:gone", "Parent:gone-registered", "Parent:gone-loaded",
        "Parent:cascade-owner", "Parent:new-1", "Parent:new-2", "Parent:new-then-deleted",
        "DerivedParent:derived-saved", "DerivedParent:derived-new", "DerivedParent:derived-deleted",
        "Child:child-saved", "Child:child-changed", "Child:child-deleted", "Child:child-new",
        "Child:cascade-child-1", "Child:cascade-child-2",
        // Last, so that the row numbers of the others stay as `rowNumbers` expects
        "Parent:gone-changed",
    ]

    struct Found: Equatable, CustomStringConvertible {
        var name: String
        var isFault: Bool
        /// `doubleProperty` of a parent, which `saved-changed` and `gone-changed` hold unsaved.
        var number: Double?
        var description: String { "\(name)\(isFault ? " (fault)" : "")\(number.map { $0 == 0 ? "" : " =\($0)" } ?? "")" }
    }

    final class World {
        let directory: URL
        let coordinator: NSPersistentStoreCoordinator
        let context: NSManagedObjectContext

        init() throws {
            let modelURL = Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd")!
            directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MergeObjectLookup_\(ProcessInfo.processInfo.globallyUniqueString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            coordinator = NSPersistentStoreCoordinator(managedObjectModel: TestModelCache.model(for: modelURL)!)
            try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: directory.appendingPathComponent("store.sql"), options: nil)
            context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            // A context holds unchanged objects weakly. Keep them, as the objects a merge works on are kept.
            context.retainsRegisteredObjects = true
        }

        deinit {
            context.performAndWait { context.reset() }
            for store in coordinator.persistentStores { try? coordinator.remove(store) }
            try? FileManager.default.removeItem(at: directory)
        }

        /// Deletes rows from the store behind the back of `context`.
        func removeRows(_ objectIDs: [NSManagedObjectID]) throws {
            let other = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
            other.persistentStoreCoordinator = coordinator
            try other.performAndWait {
                for objectID in objectIDs { other.delete(try other.existingObject(with: objectID)) }
                try other.save()
            }
        }

        /// Builds the mixed state. Call it inside `context.performAndWait`, and do the lookup
        /// in the same block: nothing may process the pending changes in between.
        func buildMixedState() throws -> [String: NSManagedObjectID] {
            var objects: [String: NSManagedObject] = [:]
            func make(_ fullName: String) {
                let parts = fullName.split(separator: ":").map(String.init)
                let object = NSEntityDescription.insertNewObject(forEntityName: parts[0], into: context)
                object.setValue(parts[1], forKey: "name")
                objects[fullName] = object
            }

            // 1. What is in the store. One save for each object, so that the row numbers
            // are the same in every run.
            let unsaved = Set(["Parent:new-1", "Parent:new-2", "Parent:new-then-deleted", "DerivedParent:derived-new", "Child:child-new"])
            for name in allNames where !unsaved.contains(name) {
                make(name)
                try context.save()
            }
            for child in ["Child:cascade-child-1", "Child:cascade-child-2"] {
                objects[child]!.setValue(objects["Parent:cascade-owner"]!, forKey: "parentWithSiblings")
            }
            try context.save()
            var ids = objects.mapValues(\.objectID)
            precondition(ids.values.allSatisfy { !$0.isTemporaryID })
            objects = [:]
            context.reset()

            // 2. A loaded object and a changed object whose rows are then deleted behind the
            // context's back. A fetch with the unsaved changes still finds the changed one.
            _ = try context.existingObject(with: ids["Parent:gone-loaded"]!).value(forKey: "name")
            try context.existingObject(with: ids["Parent:gone-changed"]!).setValue(9.0, forKey: "doubleProperty")
            try removeRows([ids["Parent:gone"]!, ids["Parent:gone-registered"]!, ids["Parent:gone-loaded"]!, ids["Parent:gone-changed"]!])

            // 3. What the context holds of the saved objects
            _ = context.object(with: ids["Parent:saved-registered"]!)
            _ = context.object(with: ids["Parent:gone-registered"]!)
            _ = try context.existingObject(with: ids["Parent:saved-loaded"]!).value(forKey: "name")
            try context.existingObject(with: ids["Parent:saved-changed"]!).setValue(7.0, forKey: "doubleProperty")
            try context.existingObject(with: ids["Child:child-changed"]!).setValue(try context.existingObject(with: ids["Parent:saved-loaded"]!), forKey: "parentWithSiblings")

            // 4. New objects, with permanent IDs as the merge gives them
            for name in allNames where unsaved.contains(name) { make(name) }
            try context.obtainPermanentIDs(for: Array(objects.values))
            for (name, object) in objects { ids[name] = object.objectID }
            precondition(ids.count == allNames.count && ids.values.allSatisfy { !$0.isTemporaryID })

            // 5. Deletions last. The children of the cascade owner are not marked yet.
            context.delete(objects["Parent:new-then-deleted"]!)
            for name in ["Parent:saved-deleted", "DerivedParent:derived-deleted", "Child:child-deleted", "Parent:cascade-owner"] {
                context.delete(try context.existingObject(with: ids[name]!))
            }
            return ids
        }
    }

    /// One lookup in a new mixed context. `names` nil means every object. The old fetch
    /// always gets the IDs of its own entity only; the lookup gets them all, unless `ownOnly`.
    static func lookup(_ names: [String]? = nil, entity: String, without: Bool = false, loadingValues: Bool = true, ownOnly: Bool = false, asUpTo315: Bool) throws -> [Found] {
        let world = try World()
        return try world.context.performAndWait {
            let ids = try world.buildMixedState()
            let asked = (names ?? allNames).filter { !(asUpTo315 || ownOnly) || $0.hasPrefix(entity + ":") }
            let chosen = Set(asked.map { ids[$0]! })
            let objects = without
                ? try MergeObjectLookup.objects(withoutIDs: chosen, entityName: entity, in: world.context, asUpTo315: asUpTo315)
                : try MergeObjectLookup.objects(withIDs: chosen, entityName: entity, loadingValues: loadingValues, in: world.context, asUpTo315: asUpTo315)
            // The fault state first: reading the name loads the object
            let faults = objects.map(\.isFault)
            return zip(objects, faults).map { object, isFault in
                let number = object.entity.attributesByName["doubleProperty"] == nil ? nil : object.value(forKey: "doubleProperty") as? Double
                return Found(name: "\(object.entity.name!):\(object.value(forKey: "name") as? String ?? "?")", isFault: isFault, number: number)
            }.sorted { $0.name < $1.name }
        }
    }

    /// The names of the objects whose IDs `existingObjectIDs` gives, in a new mixed context.
    /// The entity's fetch includes its subentities, so a DerivedParent ID is one of a Parent's
    /// own IDs here.
    static func existing(_ names: [String]? = nil, entity: String, ownOnly: Bool = false, asUpTo315: Bool) throws -> [String] {
        let world = try World()
        return try world.context.performAndWait {
            let ids = try world.buildMixedState()
            func isOwn(_ name: String) -> Bool { name.hasPrefix(entity + ":") || (entity == "Parent" && name.hasPrefix("DerivedParent:")) }
            let asked = (names ?? allNames).filter { !(asUpTo315 || ownOnly) || isOwn($0) }
            let found = try MergeObjectLookup.existingObjectIDs(among: asked.map { ids[$0]! }, entityName: entity, in: world.context, asUpTo315: asUpTo315)
            let nameOfID = Dictionary(uniqueKeysWithValues: ids.map { ($1, $0) })
            return found.map { nameOfID[$0] ?? "not asked: \($0.uriRepresentation().lastPathComponent)" }.sorted()
        }
    }

    static func names(_ names: [String]? = nil, entity: String, without: Bool = false, asUpTo315: Bool = false) throws -> [String] {
        try lookup(names, entity: entity, without: without, asUpTo315: asUpTo315).map(\.name)
    }

    /// The row numbers the comments of this suite count on: an ID of one entity and a row of
    /// another can have the same number.
    @Test("The test objects have the row numbers that make an ID of another entity a trap")
    func rowNumbers() throws {
        let world = try World()
        try world.context.performAndWait {
            let ids = try world.buildMixedState()
            func row(_ name: String) -> String { ids[name]!.uriRepresentation().lastPathComponent }
            #expect(row("Parent:saved-untouched") == "p1" && row("Child:child-saved") == "p1")
            #expect(row("Parent:saved-deleted") == "p5" && row("Child:cascade-child-2") == "p5")
        }
    }

    // MARK: - Objects with one of the IDs

    @Test("With every ID, the lookup finds the saved and the unsaved objects of the exact entity, and nothing deleted or gone, but for a changed object whose row is gone", arguments: [false, true])
    func findsByID(asUpTo315: Bool) throws {
        #expect(try Self.names(entity: "Parent", asUpTo315: asUpTo315) == [
            "Parent:gone-changed", "Parent:new-1", "Parent:new-2", "Parent:saved-changed", "Parent:saved-loaded", "Parent:saved-registered", "Parent:saved-untouched",
        ])
        #expect(try Self.names(entity: "DerivedParent", asUpTo315: asUpTo315) == ["DerivedParent:derived-new", "DerivedParent:derived-saved"])
        // The two children of the deleted cascade owner are left out
        #expect(try Self.names(entity: "Child", asUpTo315: asUpTo315) == ["Child:child-changed", "Child:child-new", "Child:child-saved"])
    }

    @Test("Only unsaved IDs, only saved IDs, and no IDs")
    func findsByIDSmallLists() throws {
        for asUpTo315 in [false, true] {
            #expect(try Self.names(["Parent:new-1", "Parent:new-then-deleted", "DerivedParent:derived-new"], entity: "Parent", asUpTo315: asUpTo315) == ["Parent:new-1"])
            #expect(try Self.names(["Parent:saved-untouched", "Parent:saved-deleted", "Parent:gone"], entity: "Parent", asUpTo315: asUpTo315) == ["Parent:saved-untouched"])
            #expect(try Self.names(["Parent:gone-changed", "Parent:gone-loaded", "Parent:gone-registered"], entity: "Parent", asUpTo315: asUpTo315) == ["Parent:gone-changed"])
            #expect(try Self.names([], entity: "Parent", asUpTo315: asUpTo315) == [])
            #expect(try Self.names(["Child:cascade-child-1"], entity: "Child", asUpTo315: asUpTo315) == [])
        }
    }

    @Test("The objects come back loaded or as faults as the old fetch gave them", arguments: [false, true])
    func faultState(loadingValues: Bool) throws {
        for entity in ["Parent", "DerivedParent", "Child"] {
            let new = try Self.lookup(entity: entity, loadingValues: loadingValues, asUpTo315: false)
            let old = try Self.lookup(entity: entity, loadingValues: loadingValues, asUpTo315: true)
            #expect(new == old, "\(entity)")
            // The premise: the two settings differ, and only for objects the context did not hold loaded
            let untouched = new.filter { $0.name.hasSuffix("saved-untouched") || $0.name.hasSuffix("derived-saved") || $0.name.hasSuffix("child-saved") }
            #expect(untouched.count == 1 && untouched.allSatisfy { $0.isFault == !loadingValues }, "\(entity) \(new)")
            #expect(new.filter { $0.name.contains("new-") || $0.name.hasSuffix("-new") }.allSatisfy { !$0.isFault })
            // The unsaved values of the changed objects are still there
            if entity == "Parent" {
                #expect(new.first { $0.name == "Parent:saved-changed" } == Found(name: "Parent:saved-changed", isFault: false, number: 7))
                #expect(new.first { $0.name == "Parent:gone-changed" } == Found(name: "Parent:gone-changed", isFault: false, number: 9))
                #expect(new.filter { $0.number != 0 }.count == 2)
            }
        }
    }

    // MARK: - Objects with none of the IDs

    @Test("With no IDs, the other lookup finds every saved and unsaved object of the exact entity, and nothing deleted or gone, but for a changed object whose row is gone", arguments: [false, true])
    func findsWithoutID(asUpTo315: Bool) throws {
        #expect(try Self.names([], entity: "Parent", without: true, asUpTo315: asUpTo315) == [
            "Parent:gone-changed", "Parent:new-1", "Parent:new-2", "Parent:saved-changed", "Parent:saved-loaded", "Parent:saved-registered", "Parent:saved-untouched",
        ])
        #expect(try Self.names([], entity: "DerivedParent", without: true, asUpTo315: asUpTo315) == ["DerivedParent:derived-new", "DerivedParent:derived-saved"])
        #expect(try Self.names([], entity: "Child", without: true, asUpTo315: asUpTo315) == ["Child:child-changed", "Child:child-new", "Child:child-saved"])
    }

    @Test("The other lookup leaves out the objects that have one of the IDs", arguments: [false, true])
    func findsWithoutIDSomeIDs(asUpTo315: Bool) throws {
        #expect(try Self.names(entity: "Parent", without: true, asUpTo315: asUpTo315) == [])
        let kept = ["Parent:new-1", "Parent:saved-loaded", "Parent:saved-untouched", "Parent:saved-deleted", "Child:child-new", "DerivedParent:derived-new"]
        #expect(try Self.names(kept, entity: "Parent", without: true, asUpTo315: asUpTo315) == ["Parent:gone-changed", "Parent:new-2", "Parent:saved-changed", "Parent:saved-registered"])
        #expect(try Self.names(kept + ["Parent:gone-changed", "Parent:saved-changed"], entity: "Parent", without: true, asUpTo315: asUpTo315) == ["Parent:new-2", "Parent:saved-registered"])
        #expect(try Self.names(kept, entity: "Child", without: true, asUpTo315: asUpTo315) == ["Child:child-changed", "Child:child-saved"])
    }

    // MARK: - Which IDs exist

    @Test("The IDs that exist are those of saved, new and changed objects of the entity and its subentities, and of nothing deleted or gone", arguments: [false, true])
    func existingIDs(asUpTo315: Bool) throws {
        #expect(try Self.existing(entity: "Parent", asUpTo315: asUpTo315) == [
            "DerivedParent:derived-new", "DerivedParent:derived-saved",
            "Parent:gone-changed", "Parent:new-1", "Parent:new-2", "Parent:saved-changed", "Parent:saved-loaded", "Parent:saved-registered", "Parent:saved-untouched",
        ])
        #expect(try Self.existing(entity: "DerivedParent", asUpTo315: asUpTo315) == ["DerivedParent:derived-new", "DerivedParent:derived-saved"])
        #expect(try Self.existing(entity: "Child", asUpTo315: asUpTo315) == ["Child:child-changed", "Child:child-new", "Child:child-saved"])
        #expect(try Self.existing([], entity: "Parent", asUpTo315: asUpTo315) == [])
        #expect(try Self.existing(["Parent:gone", "Parent:saved-deleted", "Parent:new-then-deleted", "Parent:cascade-owner"], entity: "Parent", asUpTo315: asUpTo315) == [])
    }

    @Test("For random lists of IDs the IDs that exist are what the old fetch gave, and an ID of another entity is never one of them")
    func existingIDsRandomLists() throws {
        var random = SeededRandom(state: 20261216)
        var nonEmpty = 0
        for _ in 0..<25 {
            let chosen = Self.allNames.filter { _ in random.below(2) == 0 }
            for entity in ["Parent", "DerivedParent", "Child"] {
                let new = try Self.existing(chosen, entity: entity, asUpTo315: false)
                let old = try Self.existing(chosen, entity: entity, asUpTo315: true)
                #expect(new == old, "\(entity) ids=\(chosen)")
                #expect(try Self.existing(chosen, entity: entity, ownOnly: true, asUpTo315: false) == old, "\(entity) ids=\(chosen)")
                if !new.isEmpty { nonEmpty += 1 }
            }
        }
        #expect(nonEmpty >= 50, "of 75: the lists must find something, or the comparison proves nothing")
        let children = Self.allNames.filter { $0.hasPrefix("Child:") }
        #expect(try Self.existing(children, entity: "Parent", asUpTo315: false) == [])
        #expect(try Self.existing(["Parent:saved-untouched", "Parent:new-1"], entity: "DerivedParent", asUpTo315: false) == [])
    }

    // MARK: - IDs of another entity

    @Test("The ID of an object of another entity finds nothing and hides nothing")
    func otherEntityIDs() throws {
        let children = Self.allNames.filter { $0.hasPrefix("Child:") }
        let parents = Self.allNames.filter { !$0.hasPrefix("Child:") }
        #expect(try Self.names(children, entity: "Parent") == [])
        #expect(try Self.names(children, entity: "DerivedParent") == [])
        #expect(try Self.names(parents, entity: "Child") == [])
        #expect(try Self.names(parents, entity: "Child", without: true) == ["Child:child-changed", "Child:child-new", "Child:child-saved"])
        #expect(try Self.names(children, entity: "DerivedParent", without: true) == ["DerivedParent:derived-new", "DerivedParent:derived-saved"])
        // A Parent ID is not a DerivedParent ID, and the other way round
        #expect(try Self.names(["Parent:saved-untouched", "Parent:new-1"], entity: "DerivedParent") == [])
        #expect(try Self.names(["DerivedParent:derived-saved", "DerivedParent:derived-new"], entity: "Parent") == [])
    }

    // MARK: - Any list of IDs

    @Test("For random lists of IDs both lookups give what the old fetches gave")
    func randomLists() throws {
        var random = SeededRandom(state: 20261215)
        var compared = 0, nonEmpty = 0
        for _ in 0..<25 {
            let chosen = Self.allNames.filter { _ in random.below(2) == 0 }
            for entity in ["Parent", "DerivedParent", "Child"] {
                for without in [false, true] {
                    let new = try Self.lookup(chosen, entity: entity, without: without, asUpTo315: false)
                    let newOwn = try Self.lookup(chosen, entity: entity, without: without, ownOnly: true, asUpTo315: false)
                    let old = try Self.lookup(chosen, entity: entity, without: without, asUpTo315: true)
                    #expect(new == old, "\(entity) without=\(without) ids=\(chosen)")
                    #expect(newOwn == old, "\(entity) without=\(without) ids=\(chosen)")
                    compared += 1
                    if !new.isEmpty { nonEmpty += 1 }
                }
            }
        }
        #expect(compared == 150)
        #expect(nonEmpty > 100, "the lists must find something, or the comparison proves nothing")
    }

    // MARK: - Time

    /// What the change is for. The old fetch checks each unsaved object against the whole
    /// list, so its time grows with the square of the count. The two are timed one after the
    /// other in the same process, and only their ratio is tested: at this size the old fetch
    /// takes many times longer, and a lookup that asked the store with the unsaved changes
    /// included would take about half the old time.
    @Test("With many unsaved objects the lookup is several times faster than the old fetch", arguments: ["with", "without", "exist"])
    func time(kind: String) throws {
        let without = kind == "without"
        func seconds(asUpTo315: Bool) throws -> (seconds: Double, found: Int) {
            let world = try World()
            return try world.context.performAndWait {
                let context = world.context
                func make(_ count: Int, _ prefix: String) -> [NSManagedObject] {
                    (0..<count).map { index in
                        let parent = NSEntityDescription.insertNewObject(forEntityName: "Parent", into: context)
                        parent.setValue("\(prefix)\(index)", forKey: "name")
                        return parent
                    }
                }
                let saved = make(2500, "saved")
                try context.save()
                var ids = Set(saved.map(\.objectID))
                context.reset()
                let unsaved = make(2500, "new")
                try context.obtainPermanentIDs(for: unsaved)
                ids.formUnion(unsaved.map(\.objectID))
                context.processPendingChanges()

                let start = ContinuousClock.now
                let found: Int
                switch kind {
                case "without": found = try MergeObjectLookup.objects(withoutIDs: ids, entityName: "Parent", in: context, asUpTo315: asUpTo315).count
                case "exist": found = try MergeObjectLookup.existingObjectIDs(among: Array(ids), entityName: "Parent", in: context, asUpTo315: asUpTo315).count
                default: found = try MergeObjectLookup.objects(withIDs: ids, entityName: "Parent", loadingValues: true, in: context, asUpTo315: asUpTo315).count
                }
                let elapsed = ContinuousClock.now - start
                return (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18, found)
            }
        }
        let new = try seconds(asUpTo315: false)
        let old = try seconds(asUpTo315: true)
        #expect(new.found == (without ? 0 : 5000) && old.found == new.found)
        #expect(new.seconds * 4 < old.seconds, "new \(new.seconds) s, old \(old.seconds) s")
    }
}
