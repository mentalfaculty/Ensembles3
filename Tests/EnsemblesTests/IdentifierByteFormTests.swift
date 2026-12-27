import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles

extension SyncTests {
/// "é" can be one character, or an "e" with a combining accent. Swift takes the two strings as
/// equal; the event store and Ensembles 2 have two identifiers. A merge must not mix them up.
@Suite("IdentifierByteForm", .serialized)
@MainActor
struct IdentifierByteFormTests {
    enum Mode: String, CaseIterable { case attach, oneSave, twoSaves, twoDevices }

    static let forms = ["Caf\u{E9}", "Cafe\u{301}"]

    /// A Parent for each form, with one child in each kind of relationship, named after the form's length.
    func fill(_ stack: SyncTestStack, _ mode: Mode) async throws {
        if mode == .oneSave || mode == .twoSaves { try await stack.attachStores() }
        for (i, form) in Self.forms.enumerated() {
            let context = i == 1 && mode == .twoDevices ? stack.context2 : stack.context1
            let parent = stack.insertParent(name: form, in: context)
            parent.setValue(Double(i + 1), forKey: "doubleProperty")
            for key in ["parentWithSiblings", "orderedParent"] { stack.insertChild(name: "\(key)\(i)", in: context).setValue(parent, forKey: key) }
            stack.insertChild(name: "friend\(i)", in: context).setValue(Set([parent]), forKey: "testFriends")
            if mode != .oneSave { stack.save(context) }
        }
        stack.save(stack.context1)
        if mode == .attach || mode == .twoDevices { try await stack.attachStores() }
        try await stack.syncChangesAndSuppressRebase()
    }

    func parent(_ i: Int, in context: NSManagedObjectContext, _ stack: SyncTestStack) -> NSManagedObject? {
        stack.fetchParents(in: context).first { (($0.value(forKey: "name") as? String) ?? "").utf8.elementsEqual(Self.forms[i].utf8) }
    }

    func names(_ value: Any?) -> [String] {
        let objects = (value as? NSOrderedSet)?.array as? [NSManagedObject] ?? Array(value as? Set<NSManagedObject> ?? [])
        return objects.compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    func expectBoth(_ stack: SyncTestStack, values: [Double] = [1, 2], sourceLocation: SourceLocation = #_sourceLocation) {
        for context in [stack.context1, stack.context2] {
            context.reset()
            #expect(stack.fetchParents(in: context).count == 2, sourceLocation: sourceLocation)
            for i in 0..<2 {
                let parent = parent(i, in: context, stack)
                #expect(parent?.value(forKey: "doubleProperty") as? Double == values[i], sourceLocation: sourceLocation)
                #expect(names(parent?.value(forKey: "children")) == ["parentWithSiblings\(i)"], sourceLocation: sourceLocation)
                #expect(names(parent?.value(forKey: "orderedChildren")) == ["orderedParent\(i)"], sourceLocation: sourceLocation)
                #expect(names(parent?.value(forKey: "friends")) == ["friend\(i)"], sourceLocation: sourceLocation)
            }
        }
    }

    func fullIntegration(_ stack: SyncTestStack) async throws {
        for ensemble in [stack.ensemble1, stack.ensemble2] { ensemble.eventStore.needsFullIntegration = true }
        try await stack.syncChangesAndSuppressRebase()
    }

    @Test("Both objects arrive with their own values and links", arguments: Mode.allCases)
    func bothArrive(mode: Mode) async throws {
        let stack = SyncTestStack()
        try await fill(stack, mode)
        expectBoth(stack)
        try await stack.rebaseEnsemble(stack.ensemble1)
        try await stack.syncChanges()
        try await fullIntegration(stack)
        expectBoth(stack)
    }

    @Test("An edit goes to the right object", arguments: [0, 1])
    func edit(index: Int) async throws {
        let stack = SyncTestStack()
        try await fill(stack, .twoSaves)
        stack.context1.reset()
        parent(index, in: stack.context1, stack)?.setValue(9.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await stack.syncChangesAndSuppressRebase()
        expectBoth(stack, values: index == 0 ? [9, 2] : [1, 9])
    }

    @Test("A delete removes the right object", arguments: [0, 1], [false, true])
    func delete(index: Int, editsOther: Bool) async throws {
        let stack = SyncTestStack()
        try await fill(stack, .twoSaves)
        stack.context1.reset()
        if let object = parent(index, in: stack.context1, stack) { stack.context1.delete(object) }
        if editsOther { parent(1 - index, in: stack.context1, stack)?.setValue(9.0, forKey: "doubleProperty") }
        stack.save(stack.context1)
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            #expect(stack.fetchParents(in: context).count == 1)
            let kept = parent(1 - index, in: context, stack)
            #expect(kept?.value(forKey: "doubleProperty") as? Double == (editsOther ? 9 : Double(2 - index)))
            #expect(names(kept?.value(forKey: "children")) == ["parentWithSiblings\(1 - index)"])
            #expect(names(kept?.value(forKey: "orderedChildren")) == ["orderedParent\(1 - index)"])
            #expect(names(kept?.value(forKey: "friends")) == ["friend\(1 - index)"])
        }
    }

    @Test("Both forms deleted in one save are both deleted")
    func deleteBoth() async throws {
        let stack = SyncTestStack()
        try await fill(stack, .twoSaves)
        stack.context1.reset()
        for object in stack.fetchParents(in: stack.context1) { stack.context1.delete(object) }
        stack.save(stack.context1)
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            #expect(stack.fetchParents(in: context).isEmpty)
        }
    }

    /// The forms on the "many" side: both must stay in the set, in order.
    @Test("An object can link to both forms", arguments: Mode.allCases.filter { $0 != .twoDevices })
    func linksToBothForms(mode: Mode) async throws {
        let stack = SyncTestStack()
        if mode != .attach { try await stack.attachStores() }
        let owner = stack.insertParent(name: "owner", in: stack.context1)
        let kids = Self.forms.map { stack.insertChild(name: $0, in: stack.context1) }
        if mode == .twoSaves { stack.save(stack.context1) }
        owner.setValue(NSOrderedSet(array: [kids[1], kids[0]]), forKey: "orderedChildren")
        owner.setValue(Set(kids), forKey: "friends")
        stack.save(stack.context1)
        if mode == .attach { try await stack.attachStores() }
        try await stack.syncChangesAndSuppressRebase()
        for round in 0..<2 {
            if round == 1 {
                try await stack.rebaseEnsemble(stack.ensemble1)
                try await stack.syncChanges()
                try await fullIntegration(stack)
            }
            for context in [stack.context1, stack.context2] {
                context.reset()
                let owner = stack.fetchParents(in: context).first
                let ordered = (owner?.value(forKey: "orderedChildren") as? NSOrderedSet)?.array as? [NSManagedObject] ?? []
                let lengths = ordered.map { (($0.value(forKey: "name") as? String) ?? "").utf8.count }
                // With an update event the order can be another one until the changes
                // are in a baseline, also for plain names
                #expect((mode == .twoSaves && round == 0 ? lengths.sorted(by: >) : lengths) == [6, 5])
                #expect((owner?.value(forKey: "friends") as? Set<NSManagedObject>)?.count == 2)
            }
        }
    }

    /// The saved change itself: a relationship without an inverse has nothing else to go by.
    @Test("A save records the links to both forms, added and removed")
    func recordedLinks() async throws {
        let stack = SyncTestStack()
        try await stack.ensemble1.attachPersistentStore()
        let store = stack.ensemble1.eventStore
        func lastFriends() throws -> StoredPropertyChange? {
            let event = try #require(try store.fetchEvents(types: [.save], persistentStoreIdentifier: nil).max { $0.id < $1.id })
            return try store.fetchObjectChanges(eventId: event.id, nameOfEntity: "Parent").first?.propertyChange(forPropertyName: "friends")
        }
        let owner = stack.insertParent(name: "owner", in: stack.context1)
        owner.setValue(Set(Self.forms.map { stack.insertChild(name: $0, in: stack.context1) }), forKey: "friends")
        stack.save(stack.context1)
        #expect(try lastFriends()?.addedIdentifiers?.map(\.utf8.count).sorted() == [5, 6])
        owner.setValue(Set<NSManagedObject>(), forKey: "friends")
        stack.save(stack.context1)
        #expect(try lastFriends()?.removedIdentifiers?.map(\.utf8.count).sorted() == [5, 6])
    }

    /// The other device has a row for one form only when the event file arrives.
    @Test("One save edits one form and makes the other", arguments: [0, 1])
    func editOneMakeOther(first: Int) async throws {
        let stack = SyncTestStack()
        try await stack.attachStores()
        stack.insertParent(name: Self.forms[first], in: stack.context1).setValue(1.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await stack.syncChangesAndSuppressRebase()
        stack.context1.reset()
        parent(first, in: stack.context1, stack)?.setValue(5.0, forKey: "doubleProperty")
        stack.insertParent(name: Self.forms[1 - first], in: stack.context1).setValue(7.0, forKey: "doubleProperty")
        stack.save(stack.context1)
        try await stack.syncChangesAndSuppressRebase()
        for context in [stack.context1, stack.context2] {
            context.reset()
            #expect(stack.fetchParents(in: context).count == 2)
            #expect(parent(first, in: context, stack)?.value(forKey: "doubleProperty") as? Double == 5)
            #expect(parent(1 - first, in: context, stack)?.value(forKey: "doubleProperty") as? Double == 7)
        }
    }

    /// The binary event files of Ensembles 2 hold these sets as an archived NSSet.
    @Test("An archived property change keeps the links to both forms")
    func archivedLinks() throws {
        let value = PropertyChangeValue(type: .toManyRelationship, propertyName: "friends")
        value.addedIdentifiers = Set(Self.forms.map(ByteExactKey.init))
        value.removedIdentifiers = Set(Self.forms.map(ByteExactKey.init))
        let data = try NSKeyedArchiver.archivedData(withRootObject: value, requiringSecureCoding: false)
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = false
        let decoded = try #require(unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? PropertyChangeValue)
        #expect(decoded.addedIdentifiers?.map { "\($0)".utf8.count }.sorted() == [5, 6])
        #expect(decoded.removedIdentifiers?.map { "\($0)".utf8.count }.sorted() == [5, 6])
    }

    /// Set order differs from run to run, so equal places need a rule that tells the forms apart.
    @Test("Both forms at the same place get the same order each time")
    func sameIndex() {
        func change(_ form: String) -> StoredPropertyChange {
            StoredPropertyChange(type: PropertyChangeType.orderedToManyRelationship.rawValue, propertyName: "orderedChildren", addedIdentifiers: [form], movedIdentifiersByIndex: ["0": form])
        }
        for n in 0..<40 {
            for forms in [Self.forms, Self.forms.reversed()] {
                var merged = change("\(n)\(forms[0])")
                merged.mergeToManyRelationship(from: change("\(n)\(forms[1])"), treatValueAsSubordinate: false)
                let lengths = ["0", "1"].map { merged.movedIdentifiersByIndex?[$0]?.utf8.count ?? 0 }
                #expect(lengths[0] > lengths[1])
            }
        }
    }

    @Test("The key: equal for the same bytes only, also for an NSString")
    func key() {
        let bridged = NSString(characters: [0x43, 0x61, 0x66, 0xE9], length: 4) as String
        #expect(ByteExactKey(bridged) == ByteExactKey(Self.forms[0]))
        #expect(ByteExactKey(bridged).hashValue == ByteExactKey(Self.forms[0]).hashValue)
        #expect(ByteExactKey(Self.forms[0]) != ByteExactKey(Self.forms[1]))
        #expect(ByteExactKey("") == ByteExactKey("") && ByteExactKey("") != ByteExactKey("a"))
    }
}
}
