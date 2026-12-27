import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// An attach to a store in which two objects of one entity have the same global identifier.
/// The two become one object with the to-many links of both, and all other objects go through.
@Suite("RepeatedIdentifierImport", .serialized)
@MainActor
struct RepeatedIdentifierImportTests {

    func child(_ name: String, of parent: NSManagedObject, _ key: String, in stack: SyncTestStack) {
        let child = stack.insertChild(name: name, in: stack.context1)
        child.setValue(key == "testFriends" ? Set([parent]) as Any : parent, forKey: key)
    }

    /// Two Parents with the name "same", each with one child in every kind of relationship, and `others` more Parents.
    func fill(_ stack: SyncTestStack, others: Int) {
        for i in 0..<others { child("c\(i)", of: stack.insertParent(name: "p\(i)", in: stack.context1), "parentWithSiblings", in: stack) }
        for twin in ["A", "B"] {
            let parent = stack.insertParent(name: "same", in: stack.context1)
            child("one\(twin)", of: parent, "parentWithSiblings", in: stack)
            child("many\(twin)", of: parent, "testFriends", in: stack)
            for i in 0..<2 { child("ordered\(twin)\(i)", of: parent, "orderedParent", in: stack) }
        }
        stack.save(stack.context1)
    }

    func names(_ value: Any?) -> Set<String> {
        let objects = (value as? NSOrderedSet)?.array as? [NSManagedObject] ?? Array(value as? Set<NSManagedObject> ?? [])
        return Set(objects.compactMap { $0.value(forKey: "name") as? String })
    }

    func expectOneWithTheLinksOfBoth(_ context: NSManagedObjectContext, others: Int, _ stack: SyncTestStack, sourceLocation: SourceLocation = #_sourceLocation) {
        context.reset()
        let parents = stack.fetchParents(in: context)
        let same = parents.filter { $0.value(forKey: "name") as? String == "same" }
        #expect(parents.count == others + 1, sourceLocation: sourceLocation)
        #expect(same.count == 1, sourceLocation: sourceLocation)
        #expect(names(same.first?.value(forKey: "children")) == ["oneA", "oneB"], sourceLocation: sourceLocation)
        #expect(names(same.first?.value(forKey: "friends")) == ["manyA", "manyB"], sourceLocation: sourceLocation)
        #expect(names(same.first?.value(forKey: "orderedChildren")) == ["orderedA0", "orderedA1", "orderedB0", "orderedB1"], sourceLocation: sourceLocation)
        let linked = parents.filter { ($0.value(forKey: "name") as? String)?.hasPrefix("p") == true && ($0.value(forKey: "children") as? Set<NSManagedObject>)?.count == 1 }
        #expect(linked.count == others, sourceLocation: sourceLocation)
        #expect(stack.fetchChildren(in: context).count == others + 8, sourceLocation: sourceLocation)
    }

    /// Batch size 1: the two are in different batches. 0: the default, all in one batch.
    @Test("Two objects with one identifier become one, and nothing else is lost", arguments: [0, 1, 7])
    func repeatedIdentifier(batchSize: Int) async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSize == 0 ? nil : ["Parent": batchSize, "Child": batchSize])
        fill(stack, others: 20)
        try await stack.attachStores()
        stack.context1.reset()
        #expect(stack.fetchParents(in: stack.context1).count == 22, "the attach itself changes nothing in the app's store")
        try await stack.syncChangesAndSuppressRebase()
        expectOneWithTheLinksOfBoth(stack.context2, others: 20, stack)

        for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
        try await stack.syncChangesAndSuppressRebase()
        expectOneWithTheLinksOfBoth(stack.context1, others: 20, stack)
        expectOneWithTheLinksOfBoth(stack.context2, others: 20, stack)

        try await stack.rebaseEnsemble(stack.ensemble1)
        try await stack.syncChanges()
        expectOneWithTheLinksOfBoth(stack.context1, others: 20, stack)
        expectOneWithTheLinksOfBoth(stack.context2, others: 20, stack)
    }

    @Test("The baseline holds one change for the repeated identifier")
    func oneChangePerIdentifier() async throws {
        let stack = SyncTestStack()
        fill(stack, others: 3)
        try await stack.ensemble1.attachPersistentStore()
        let store = stack.ensemble1.eventStore
        let baseline = try #require(try store.fetchBaselineEvents().first)
        let changes = try store.fetchObjectChanges(eventId: baseline.id, nameOfEntity: "Parent")
        #expect(changes.count == 4)
        #expect(Set(changes.map(\.globalIdentifierId)).count == 4)

        // The change itself has the links of both. A device can also get them from the other
        // side of a relationship, but not for a relationship without an inverse.
        let added = Set(changes.compactMap { $0.propertyChange(forPropertyName: "friends")?.addedIdentifiers }.joined())
        #expect(added == ["manyA", "manyB"])
    }

    /// As two devices of one app that makes its own singleton at the first launch.
    @Test("A repeated singleton joins the one that another device has")
    func singletonOnBothDevices() async throws {
        let stack = SyncTestStack()
        fill(stack, others: 0)
        stack.insertParent(name: "same", in: stack.context2)
        stack.save(stack.context2)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        expectOneWithTheLinksOfBoth(stack.context1, others: 0, stack)
        expectOneWithTheLinksOfBoth(stack.context2, others: 0, stack)
    }

    @Test("The same identifier in two entities is no repeat")
    func sameIdentifierInTwoEntities() async throws {
        let stack = SyncTestStack()
        child("same", of: stack.insertParent(name: "same", in: stack.context1), "parentWithSiblings", in: stack)
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        stack.context2.reset()
        #expect(names(stack.fetchParents(in: stack.context2).first?.value(forKey: "children")) == ["same"])
    }

    /// The first of the two in the store wins, for all its values, also an empty one. A merge of
    /// two objects with one identifier takes the values of one object too, and an empty value
    /// counts there, as in Ensembles 2.
    @Test("Both devices end with the values of the same object", arguments: [0, 1])
    func values(batchSize: Int) async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSize == 0 ? nil : ["Parent": batchSize])
        for i in 1...2 {
            let parent = stack.insertParent(name: "same", in: stack.context1)
            parent.setValue(Double(i), forKey: "doubleProperty")
            parent.setValue(Int64(i), forKey: "integer64Attribute")
            if i == 2 { parent.setValue(Date(), forKey: "date") } // the first has none
            parent.setValue(Data(repeating: UInt8(i), count: 20_000), forKey: "data") // over 10 KB: a data file
            stack.save(stack.context1)
        }
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
        try await stack.syncChanges()
        for context in [stack.context1, stack.context2] {
            context.reset()
            let parents = stack.fetchParents(in: context)
            #expect(parents.count == 1)
            #expect(parents.first?.value(forKey: "doubleProperty") as? Double == 1)
            #expect(parents.first?.value(forKey: "integer64Attribute") as? Int64 == 1)
            #expect(parents.first?.value(forKey: "date") == nil)
            #expect(parents.first?.value(forKey: "data") as? Data == Data(repeating: 1, count: 20_000))
        }
    }

    /// The app holds its objects during the sync and saves after it, as a running app does. The
    /// full integration removes one of the two from the app's store; its children must not go with it.
    @Test("The children of the removed object stay, also after the app saves", arguments: [false, true])
    func runningApp(device2HasOne: Bool) async throws {
        let stack = SyncTestStack()
        fill(stack, others: 0)
        if device2HasOne { stack.insertParent(name: "same", in: stack.context2); stack.save(stack.context2) }
        var held: [NSManagedObject] = []
        for parent in stack.fetchParents(in: stack.context1) {
            held.append(parent)
            for key in ["children", "friends"] { held += Array(parent.value(forKey: key) as! Set<NSManagedObject>) }
            held += (parent.value(forKey: "orderedChildren") as! NSOrderedSet).array as! [NSManagedObject]
        }
        for object in held { _ = object.value(forKey: "name") }
        #expect(held.count == 10)
        try await stack.attachStores()
        for _ in 0..<2 {
            for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
            try await stack.syncChangesAndSuppressRebase()
            for context in [stack.context1, stack.context2] where context.hasChanges { stack.save(context) }
        }
        try await stack.syncChangesAndSuppressRebase()
        withExtendedLifetime(held) {}
        expectOneWithTheLinksOfBoth(stack.context1, others: 0, stack)
        expectOneWithTheLinksOfBoth(stack.context2, others: 0, stack)
    }

    /// The store of events compares bytes, so these are two identifiers.
    /// With batches of 2, the second batch asks for both forms when only the first one is stored.
    @Test("Identifiers that differ only in their bytes are no repeat", arguments: [0, 2])
    func canonicallyEqualIdentifiers(batchSize: Int) async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: batchSize == 0 ? nil : ["Parent": batchSize])
        let names = batchSize == 0 ? ["Caf\u{E9}", "Cafe\u{301}", "plain"] : ["Caf\u{E9}", "plain", "Caf\u{E9}", "Cafe\u{301}"]
        for name in names {
            stack.insertParent(name: name, in: stack.context1)
            stack.save(stack.context1)
        }
        try await stack.ensemble1.attachPersistentStore()
        let store = stack.ensemble1.eventStore
        let baseline = try #require(try store.fetchBaselineEvents().first)
        #expect(Set(try store.fetchObjectChanges(eventId: baseline.id, nameOfEntity: "Parent").map(\.globalIdentifierId)).count == 3)
    }

    /// Not an import: the devices are attached already.
    @Test("One save with a repeated identifier keeps the links to both objects")
    func linksInOneSave() async throws {
        let stack = SyncTestStack()
        try await stack.attachStores()
        fill(stack, others: 0)
        try await stack.syncChangesAndSuppressRebase()
        for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            let children = stack.fetchParents(in: context).reduce(into: Set<String>()) { $0.formUnion(names($1.value(forKey: "children"))) }
            #expect(children == ["oneA", "oneB"])
        }
    }

    /// The attach does not ask for a full integration: that would also remove objects that the
    /// event store does not have for another reason.
    @Test("The app's own store keeps both objects at the first sync of a single device")
    func ownStoreIsNotChanged() async throws {
        let stack = SyncTestStack()
        fill(stack, others: 3)
        try await stack.ensemble1.attachPersistentStore()
        #expect(!stack.ensemble1.eventStore.needsFullIntegration)
        try await stack.syncEnsemble(stack.ensemble1)
        stack.context1.reset()
        #expect(stack.fetchParents(in: stack.context1).count == 5)
        #expect(stack.fetchChildren(in: stack.context1).count == 11)
    }

    @Test("One save with a repeat of an identifier that another device made keeps the links to both")
    func linksInOneSaveToAKnownIdentifier() async throws {
        let stack = SyncTestStack()
        try await stack.attachStores()
        stack.insertParent(name: "same", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncChangesAndSuppressRebase()
        stack.context1.reset()
        for parent in stack.fetchParents(in: stack.context1) { stack.context1.delete(parent) }
        stack.save(stack.context1)
        fill(stack, others: 0)
        try await stack.syncChangesAndSuppressRebase()
        for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            let children = stack.fetchParents(in: context).reduce(into: Set<String>()) { $0.formUnion(names($1.value(forKey: "children"))) }
            #expect(children == ["oneA", "oneB"])
        }
    }

    @Test("An object without an identifier is left out alone")
    func oneObjectWithoutIdentifier() async throws {
        let stack = SyncTestStack()
        try await stack.ensemble1.attachPersistentStore()
        let parents = ["p0", "p1", "p2"].map { stack.insertParent(name: $0, in: stack.context1) }
        stack.save(stack.context1)
        let store = stack.ensemble1.eventStore
        try store.clearGlobalIdentifierStoreURIs(matching: [parents[1].objectID.uriRepresentation().absoluteString])

        let builder = EventBuilder(eventStore: store)
        builder.ensemble = stack.ensemble1
        builder.makeNewEvent(ofType: .baseline)
        try builder.addChanges(forImportedObjects: parents, in: stack.context1)
        try builder.throwIfIncomplete()
        let event = try #require(builder.event)
        #expect(try store.fetchObjectChanges(eventId: event.id).count == 2)
    }

    @Test("Three objects with one identifier become one, also over two batches")
    func threeObjects() async throws {
        let stack = SyncTestStack(rootDirectory: nil, batchSizes: ["Parent": 2])
        for i in 0..<3 { child("one\(i)", of: stack.insertParent(name: "same", in: stack.context1), "parentWithSiblings", in: stack) }
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChangesAndSuppressRebase()
        stack.context2.reset()
        let parents = stack.fetchParents(in: stack.context2)
        #expect(parents.count == 1)
        #expect(names(parents.first?.value(forKey: "children")) == ["one0", "one1", "one2"])
    }
}
}
