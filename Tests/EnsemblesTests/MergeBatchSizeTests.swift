import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory

// MARK: - The number an entity gets

@Suite("MergeBatchSize")
struct MergeBatchSizeTests {

    private func entity(named name: String, modelBatchSize: Int?) -> NSEntityDescription {
        let entity = NSEntityDescription()
        entity.name = name
        if let modelBatchSize { entity.userInfo = ["CDEMigrationBatchSizeKey": modelBatchSize] }
        return entity
    }

    @Test("A setting for the entity replaces the model's key; without one the key counts")
    func settingReplacesModelKey() {
        let withKey = entity(named: "Photo", modelBatchSize: 50)
        #expect(withKey.mergeBatchSize(overrides: [:]) == 50)
        #expect(withKey.mergeBatchSize(overrides: ["Other": 7]) == 50)
        #expect(withKey.mergeBatchSize(overrides: ["Photo": 10]) == 10)
        #expect(withKey.mergeBatchSize(overrides: ["Photo": 0]) == 0)
        #expect(withKey.mergeBatchSize(overrides: ["Photo": -3]) == 0)

        let withoutKey = entity(named: "LogEntry", modelBatchSize: nil)
        #expect(withoutKey.mergeBatchSize(overrides: [:]) == 0)
        #expect(withoutKey.mergeBatchSize(overrides: ["LogEntry": 5000]) == 5000)
    }

    // MARK: Relationships that must not be empty

    /// Entities "A" and "B", with `A.toB` and `B.toA` as inverses.
    private func model(aToMany: Bool, bToMany: Bool, configure: (_ aToB: NSRelationshipDescription, _ bToA: NSRelationshipDescription) -> Void) -> NSManagedObjectModel {
        let a = entity(named: "A", modelBatchSize: nil)
        let b = entity(named: "B", modelBatchSize: nil)
        let aToB = relationship("toB", to: b, toMany: aToMany)
        let bToA = relationship("toA", to: a, toMany: bToMany)
        aToB.inverseRelationship = bToA
        bToA.inverseRelationship = aToB
        configure(aToB, bToA)
        a.properties = [aToB]
        b.properties = [bToA]
        let model = NSManagedObjectModel()
        model.entities = [a, b]
        return model
    }

    private func relationship(_ name: String, to destination: NSEntityDescription, toMany: Bool) -> NSRelationshipDescription {
        let relationship = NSRelationshipDescription()
        relationship.name = name
        relationship.destinationEntity = destination
        relationship.minCount = 0
        relationship.maxCount = toMany ? 0 : 1
        relationship.isOptional = true
        return relationship
    }

    private func atRisk(_ model: NSManagedObjectModel, batchSizes: [String: Int] = ["B": 10]) -> [String] {
        model.requiredRelationshipsAtRiskInBatchedMerge(batchSizes: batchSizes).map { "\($0.entity.name!).\($0.name)" }
    }

    @Test("Optional relationships are not reported")
    func optionalRelationships() {
        #expect(atRisk(model(aToMany: true, bToMany: false) { _, _ in }) == [])
        #expect(atRisk(model(aToMany: true, bToMany: true) { _, _ in }) == [])
    }

    @Test("No batch size: nothing is reported, whatever the relationships demand")
    func noBatchSize() {
        let demanding = model(aToMany: true, bToMany: false) { aToB, bToA in
            aToB.minCount = 1
            aToB.isOptional = false
            bToA.isOptional = false
        }
        #expect(atRisk(demanding, batchSizes: [:]) == [])
        #expect(atRisk(demanding, batchSizes: ["B": 0]) == [])
        #expect(atRisk(demanding, batchSizes: ["Other": 5]) == [])
    }

    @Test("A batch size on any entity reports every relationship that must not be empty")
    func everyRequiredRelationship() {
        let demanding = model(aToMany: true, bToMany: false) { aToB, bToA in
            aToB.minCount = 1
            aToB.isOptional = false
            bToA.isOptional = false
        }
        #expect(atRisk(demanding, batchSizes: ["A": 5]) == ["A.toB", "B.toA"])
        #expect(atRisk(demanding, batchSizes: ["B": 5]) == ["A.toB", "B.toA"])
    }

    @Test("A required to-one is reported on either side of a one-to-many")
    func requiredToOne() {
        // Also when the merge sets it at the insert: a delete of the object it points to
        // empties it again (see the sync test below).
        #expect(atRisk(model(aToMany: true, bToMany: false) { _, bToA in bToA.isOptional = false }) == ["B.toA"])
        #expect(atRisk(model(aToMany: false, bToMany: true) { aToB, _ in aToB.isOptional = false }) == ["A.toB"])
    }

    @Test("Core Data allows an empty to-many when it is optional, or has no minimum count: not reported")
    func toManyThatMayBeEmpty() {
        #expect(atRisk(model(aToMany: true, bToMany: false) { aToB, _ in aToB.minCount = 1 }) == [])
        #expect(atRisk(model(aToMany: true, bToMany: false) { aToB, _ in aToB.isOptional = false }) == [])
        #expect(atRisk(model(aToMany: true, bToMany: false) { aToB, _ in aToB.minCount = 1; aToB.isOptional = false }) == ["A.toB"])
    }

    @Test("A batch size from the model's key counts as one from the setting")
    func batchSizeFromModelKey() {
        let model = model(aToMany: false, bToMany: true) { aToB, _ in aToB.isOptional = false }
        model.entitiesByName["B"]!.userInfo = ["CDEMigrationBatchSizeKey": 10]
        #expect(atRisk(model, batchSizes: [:]) == ["A.toB"])
        #expect(atRisk(model, batchSizes: ["B": 0]) == [])
    }

    @Test("Ignored and transient relationships are not reported")
    func ignoredAndTransientRelationships() {
        #expect(atRisk(model(aToMany: false, bToMany: true) { aToB, _ in
            aToB.isOptional = false
            aToB.userInfo = ["CDEIgnoredKey": true]
        }) == [])
        #expect(atRisk(model(aToMany: false, bToMany: true) { aToB, _ in
            aToB.isOptional = false
            aToB.isTransient = true
        }) == [])
        let ignoredDestination = model(aToMany: false, bToMany: true) { aToB, _ in aToB.isOptional = false }
        ignoredDestination.entitiesByName["B"]!.userInfo = ["CDEIgnoredKey": true]
        #expect(atRisk(ignoredDestination, batchSizes: ["A": 10]) == [])
    }

    @Test("An inherited relationship is reported once, for the entity that declares it")
    func inheritedRelationship() {
        let parent = entity(named: "Parent", modelBatchSize: 10)
        let child = entity(named: "Sub", modelBatchSize: nil)
        let other = entity(named: "Other", modelBatchSize: nil)
        let link = relationship("other", to: other, toMany: false)
        link.isOptional = false
        parent.properties = [link]
        parent.subentities = [child]
        let model = NSManagedObjectModel()
        model.entities = [parent, child, other]
        #expect(model.entitiesByName["Sub"]!.relationshipsByName["other"] != nil)
        #expect(atRisk(model, batchSizes: [:]) == ["Parent.other"])
    }

    // MARK: The containers pass the setting on

    @Test("The configuration has no batch sizes by default, and the container passes them to the ensemble")
    func containerPassesSetting() throws {
        #expect(EnsembleContainerConfiguration().mergeBatchSizes.isEmpty)

        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("MergeBatchSize_\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let modelURL = Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd")!
        let model = NSManagedObjectModel(contentsOf: modelURL)!
        let configuration = EnsembleContainerConfiguration(autoSyncPolicy: .manual, mergeBatchSizes: ["Parent": 3], localDataRootDirectoryURL: root)
        let container = try #require(CoreDataEnsembleContainer(
            name: "MergeBatchSize",
            storeURL: root.appendingPathComponent("store.sqlite"),
            managedObjectModel: model,
            managedObjectModels: [model],
            cloudFileSystem: MemoryCloudFileSystem(),
            configuration: configuration
        ))
        defer { container.ensemble.dismantle() }
        #expect(container.ensemble.mergeBatchSizes == ["Parent": 3])
        #expect(container.ensemble.eventStore.mergeBatchSizes == ["Parent": 3])
    }
}

// MARK: - In a merge

extension SyncTests {
@Suite("MergeBatchSizeSync", .serialized)
@MainActor
struct MergeBatchSizeSyncTests {

    /// A stack with no batch size from the model. Other tests change the cached test model.
    private func cleanStack(modifyModel: ((NSManagedObjectModel) -> Void)? = nil) -> SyncTestStack {
        SyncTestStack(rootDirectory: nil, batchSizes: [:], modifyModel: modifyModel)
    }

    /// Counts the merge saves of device 2 for 6 new parents.
    private func mergeSaves(stack: SyncTestStack, configure: (CoreDataEnsemble) -> Void) async throws -> Int {
        try await stack.attachStores()
        for i in 0..<6 { stack.insertParent(name: "p\(i)", in: stack.context1) }
        stack.save(stack.context1)
        configure(stack.ensemble2)

        var saves = 0
        stack.didMergeBlock = { ensemble in if ensemble === stack.ensemble2 { saves += 1 } }
        try await stack.syncChanges()
        #expect(stack.fetchParents(in: stack.context2).count == 6)
        return saves
    }

    @Test("With no setting a merge is one save; with a batch size it saves after each batch")
    func settingBatchesTheMerge() async throws {
        #expect(try await mergeSaves(stack: cleanStack()) { _ in } == 1)
        #expect(try await mergeSaves(stack: cleanStack()) { $0.mergeBatchSizes = ["Parent": 2] } == 3)
        #expect(try await mergeSaves(stack: cleanStack()) { $0.mergeBatchSizes = ["Child": 2] } == 1)
    }

    @Test("A setting of 0 turns off the batch size from the model")
    func zeroTurnsOffModelKey() async throws {
        #expect(try await mergeSaves(stack: SyncTestStack(rootDirectory: nil, batchSizes: ["Parent": 2])) { _ in } == 3)
        #expect(try await mergeSaves(stack: SyncTestStack(rootDirectory: nil, batchSizes: ["Parent": 2])) { $0.mergeBatchSizes = ["Parent": 0] } == 1)
    }

    // MARK: Why there is no batch size for all entities

    private func capturingLog<T>(_ lines: LogLines, _ body: () throws -> T) rethrows -> T {
        try LogCapture.$observer.withValue({ message, level in lines.append(level, message) }, operation: body)
    }

    /// The sync of device 2, which must fail with a Core Data validation error.
    private func validationFailure(ofSyncOn stack: SyncTestStack) async -> NSError? {
        do {
            try await stack.syncEnsemble(stack.ensemble2)
            Issue.record("The sync did not fail")
            return nil
        } catch {
            let error = error as NSError
            #expect(error.domain == NSCocoaErrorDomain)
            #expect((NSValidationErrorMinimum...NSValidationErrorMaximum).contains(error.code), "\(error.code)")
            return error
        }
    }

    private func requireParent(_ model: NSManagedObjectModel) {
        for name in ["Child", "DerivedChild"] {
            model.entitiesByName[name]!.relationshipsByName["parentWithSiblings"]!.isOptional = false
        }
    }

    private func insertParent(_ name: String, children: Int, in stack: SyncTestStack) {
        let parent = stack.insertParent(name: name, in: stack.context1)
        for c in 0..<children { stack.insertChild(name: "\(name)-c\(c)", in: stack.context1).setValue(parent, forKey: "parentWithSiblings") }
    }

    @Test("A required relationship fails a batched merge; it is logged when the size is set, and as an error at the failure")
    func requiredRelationshipFailsBatchedMerge() async throws {
        // One save: the children and their parent arrive together.
        let unbatched = cleanStack(modifyModel: requireParent)
        try await unbatched.attachStores()
        insertParent("p", children: 4, in: unbatched)
        unbatched.save(unbatched.context1)
        try await unbatched.syncChanges()
        #expect(unbatched.fetchChildren(in: unbatched.context2).count == 4)

        // Batches of children: Child comes before Parent, so the first batch is saved
        // before the parent exists.
        // The ensembles run their work in a task they start when they are made. Made here,
        // that task carries the log observer, so the lines of the merge are captured too.
        let lines = LogLines()
        let batched = capturingLog(lines) { cleanStack(modifyModel: requireParent) }
        try await batched.attachStores()
        insertParent("p", children: 4, in: batched)
        batched.save(batched.context1)
        capturingLog(lines) { batched.ensemble2.mergeBatchSizes = ["Child": 2] }
        #expect(lines.all(.warning).filter { $0.contains("Child.parentWithSiblings must not be empty") }.count == 1)

        try await batched.syncEnsemble(batched.ensemble1)
        #expect(await validationFailure(ofSyncOn: batched) != nil)
        #expect(lines.all(.error).contains { $0.contains("failed validation while merge batch sizes are in use") && $0.contains("Child.parentWithSiblings") })
        #expect(batched.fetchChildren(in: batched.context2).isEmpty)
    }

    /// The relationship is set when the child is inserted, because Parent is merged first.
    /// A delete of the parent still empties it before a batch save.
    @Test("A required relationship to an earlier entity fails when a merge deletes the object it points to")
    func deleteOfRequiredDestinationFailsBatchedMerge() async throws {
        func makeStack() -> SyncTestStack {
            cleanStack(modifyModel: { model in
                requireParent(model)
                for name in ["Parent", "DerivedParent"] { model.entitiesByName[name]!.userInfo = ["CDEMigrationPriorityKey": 5000] }
            })
        }
        func deleteFamily(in stack: SyncTestStack) {
            for object in stack.fetchChildren(in: stack.context1) + stack.fetchParents(in: stack.context1) { stack.context1.delete(object) }
            stack.save(stack.context1)
        }

        for batchSizes in [[String: Int](), ["Child": 2], ["Parent": 1]] {
            let stack = makeStack()
            try await stack.attachStores()
            stack.ensemble2.mergeBatchSizes = batchSizes
            insertParent("p", children: 4, in: stack)
            stack.save(stack.context1)
            try await stack.syncChanges()
            #expect(stack.fetchChildren(in: stack.context2).count == 4, "\(batchSizes)")

            deleteFamily(in: stack)
            try await stack.syncEnsemble(stack.ensemble1)
            if batchSizes.isEmpty {
                try await stack.syncEnsemble(stack.ensemble2)
                #expect(stack.fetchChildren(in: stack.context2).isEmpty)
            } else {
                #expect(await validationFailure(ofSyncOn: stack) != nil, "\(batchSizes)")
            }
        }
    }

    /// The entity with the demand has no batch size itself, and is merged first.
    @Test("A minimum count on an earlier entity with no batch size fails when a later entity saves a batch")
    func minimumCountOnUnbatchedEarlierEntity() async throws {
        func makeStack() -> SyncTestStack {
            cleanStack(modifyModel: { model in
                for name in ["Parent", "DerivedParent"] {
                    let entity = model.entitiesByName[name]!
                    entity.relationshipsByName["children"]!.minCount = 1
                    entity.relationshipsByName["children"]!.isOptional = false
                    entity.userInfo = ["CDEMigrationPriorityKey": 5000]
                }
            })
        }
        // Three parents with two children each. The children connect themselves when they
        // are inserted, so a batch of two children gives at most two of the parents a child
        // before the first batch save.
        func insertFamilies(in stack: SyncTestStack) {
            for p in 0..<3 { insertParent("p\(p)", children: 2, in: stack) }
            stack.save(stack.context1)
        }

        let unbatched = makeStack()
        try await unbatched.attachStores()
        insertFamilies(in: unbatched)
        try await unbatched.syncChanges()
        #expect(unbatched.fetchChildren(in: unbatched.context2).count == 6)

        let batched = makeStack()
        try await batched.attachStores()
        insertFamilies(in: batched)
        batched.ensemble2.mergeBatchSizes = ["Child": 2]
        try await batched.syncEnsemble(batched.ensemble1)
        #expect(await validationFailure(ofSyncOn: batched) != nil)
    }

    // MARK: When the warnings are logged

    @Test("No warning without batch sizes or for optional relationships, and none for setting the same value again")
    func noWarningWhenNothingCanFail() {
        let lines = LogLines()
        // The ensembles' own tasks log to `lines` too: count only the lines this test is about.
        func mustNotBeEmpty() -> [String] { lines.all(.warning).filter { $0.contains("must not be empty") } }
        let optional = cleanStack()
        capturingLog(lines) {
            optional.ensemble2.mergeBatchSizes = ["Parent": 2]
            optional.ensemble2.mergeBatchSizes = [:]
        }
        #expect(mustNotBeEmpty() == [])

        let required = capturingLog(lines) { cleanStack(modifyModel: requireParent) }
        #expect(mustNotBeEmpty() == [])
        capturingLog(lines) {
            required.ensemble2.mergeBatchSizes = ["Parent": 2]
            required.ensemble2.mergeBatchSizes = ["Parent": 2]
        }
        #expect(mustNotBeEmpty().count == 1)
    }

    @Test("A batch size from the model's key is warned about when the ensemble is made")
    func warningForModelKeyAtInit() {
        let lines = LogLines()
        let stack = capturingLog(lines) {
            SyncTestStack(rootDirectory: nil, batchSizes: ["Parent": 2], modifyModel: requireParent)
        }
        // Once for each of the stack's two ensembles.
        #expect(lines.all(.warning).filter { $0.contains("Child.parentWithSiblings must not be empty") }.count == 2)
        _ = stack
    }

    @Test("A batch size for a name that is no entity is warned about")
    func warningForUnknownEntityName() {
        let lines = LogLines()
        let stack = cleanStack()
        capturingLog(lines) { stack.ensemble2.mergeBatchSizes = ["Parent": 2, "Parnet": 2] }
        #expect(lines.all(.warning).count == 1)
        #expect(lines.all(.warning).first?.contains("\"Parnet\"") == true)
    }

    // MARK: The merge handler

    /// The docs say: with batch sizes the merge handler runs after each batch save, and a
    /// save from it is a save during the merge: it stops the merge at the next batch save,
    /// and the sync starts the merge again.
    @Test("With a batch size, a save from the merge handler stops the merge at the next batch save; the sync does the merge again, and the data is still right")
    func saveFromTheMergeHandlerRepeatsTheMerge() async throws {
        let lines = LogLines()
        let stack = capturingLog(lines) { cleanStack() }
        try await stack.attachStores()
        for i in 0..<6 { stack.insertParent(name: "p\(i)", in: stack.context1) }
        stack.save(stack.context1)
        stack.ensemble2.mergeBatchSizes = ["Parent": 2]
        try await stack.syncEnsemble(stack.ensemble1)

        // An app that reacts to merged data with a save of its own, once.
        var calls = 0
        var parentsAtFirstCall = -1
        var retriedBeforeSecondCall = false
        // The handler runs on the merge's queue: a closure made here would be checked for the main actor.
        let retryText = "A save aborted the merge. Retrying"
        stack.didMergeBlock = { ensemble in
            guard ensemble === stack.ensemble2 else { return }
            calls += 1
            if calls == 2 { retriedBeforeSecondCall = lines.has(.trace, retryText) }
            guard calls == 1 else { return }
            parentsAtFirstCall = stack.fetchParents(in: stack.context2).count
            // The merge calls this on its own queue; the context belongs to the main queue.
            stack.context2.performAndWait { _ = stack.insertParent(name: "reaction", in: stack.context2) }
            stack.save(stack.context2)
        }
        try await stack.syncEnsemble(stack.ensemble2)
        stack.didMergeBlock = nil

        #expect(parentsAtFirstCall == 2, "at the first call the store holds the first batch only; it held \(parentsAtFirstCall)")
        #expect(lines.has(.trace, retryText), "the sync did not do the merge again")
        // The first attempt stopped at its second batch save, so it called the handler once.
        // The other calls come from the merge that the sync did again.
        #expect(calls >= 2, "the repeated merge saved no batch; the handler ran \(calls) times")
        #expect(retriedBeforeSecondCall, "the merge went on to another batch save after the handler's save")

        try await stack.syncChanges()
        let expected = (0..<6).map { "p\($0)" } + ["reaction"]
        for context in [stack.context1, stack.context2] {
            #expect(stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted() == expected)
        }
    }

    // MARK: A merge that stops after a batch save

    /// What a store file holds, read through a new connection to the file: only committed state.
    private func committedState(at storeURL: URL, model: NSManagedObjectModel) throws -> [String] {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: [NSReadOnlyPersistentStoreOption: true])
        let context = NSManagedObjectContext(.privateQueue)
        context.persistentStoreCoordinator = coordinator
        return try context.performAndWait {
            var lines: [String] = []
            for parent in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Parent")) {
                lines.append("Parent \(parent.value(forKey: "name") as? String ?? "nil") \(parent.value(forKey: "doubleProperty") as? Double ?? 0)")
            }
            for child in try context.fetch(NSFetchRequest<NSManagedObject>(entityName: "Child")) {
                let parent = (child.value(forKey: "parentWithSiblings") as? NSManagedObject)?.value(forKey: "name") as? String
                lines.append("Child \(child.value(forKey: "name") as? String ?? "nil") of \(parent ?? "no parent")")
            }
            return lines.sorted()
        }
    }

    private func insertFamily(_ index: Int, in stack: SyncTestStack) {
        let parent = stack.insertParent(name: "p\(index)", in: stack.context2)
        for c in 0..<2 { stack.insertChild(name: "p\(index)-c\(c)", in: stack.context2).setValue(parent, forKey: "parentWithSiblings") }
    }

    /// Device 2 makes six families.
    private func makeFamilies(in stack: SyncTestStack) {
        for p in 0..<6 { insertFamily(p, in: stack) }
        stack.save(stack.context2)
    }

    /// Device 2 changes values, deletes a family, adds three and moves a child.
    private func changeFamilies(in stack: SyncTestStack) {
        for p in [0, 2, 4, 5] { stack.fetchParent(named: "p\(p)", in: stack.context2)!.setValue(Double(p) + 0.5, forKey: "doubleProperty") }
        for c in 0..<2 { stack.context2.delete(stack.fetchChild(named: "p1-c\(c)", in: stack.context2)!) }
        stack.context2.delete(stack.fetchParent(named: "p1", in: stack.context2)!)
        for p in 6..<9 { insertFamily(p, in: stack) }
        stack.fetchChild(named: "p3-c0", in: stack.context2)!.setValue(stack.fetchParent(named: "p5", in: stack.context2), forKey: "parentWithSiblings")
        stack.save(stack.context2)
    }

    enum StoppedMergeStory: String, CaseIterable, Sendable { case newObjects, changesAndDeletions }

    /// Runs a story up to the merge on device 1 that the test is about. Device 2 makes the data.
    private func prepare(_ story: StoppedMergeStory, on stack: SyncTestStack) async throws {
        try await stack.attachStores()
        makeFamilies(in: stack)
        if story == .changesAndDeletions {
            try await stack.syncChanges()
            changeFamilies(in: stack)
        }
        try await stack.syncEnsemble(stack.ensemble2)
    }

    /// The docs say: if a merge stops after a batch save, the store holds the batches saved
    /// so far until a later merge applies the rest. Here the delegate refuses the save that
    /// follows the first batch save. The next merge, by the same ensemble or by a new one
    /// for the same store (an app launch), must give the data of a merge with no batch size
    /// and no stop: nothing lost, and no object a second time.
    ///
    /// Not covered: a kill. Here the merge ends in order, so its clean-up ran before the new
    /// ensemble is made. `UnfinishedMergeAddressTests` has the kills, with no batch size.
    @Test("A merge that stops after a batch save: the next merge applies the rest, with no second copy",
          arguments: StoppedMergeStory.allCases, [false, true])
    func laterMergeFinishesAStoppedBatchedMerge(story: StoppedMergeStory, relaunch: Bool) async throws {
        // The control: no batch size, no stop.
        let control = cleanStack()
        try await prepare(story, on: control)
        try await control.syncChanges()
        let expected = try committedState(at: control.testStoreURL1, model: control.model1)
        #expect(try committedState(at: control.testStoreURL2, model: control.model2) == expected)
        #expect(expected.count == (story == .newObjects ? 18 : 24), "\(expected)")

        let stack = cleanStack()
        try await prepare(story, on: stack)
        let before = try committedState(at: stack.testStoreURL1, model: stack.model1)
        stack.ensemble1.mergeBatchSizes = ["Parent": 2]

        var batchSaves = 0
        stack.didMergeBlock = { ensemble in
            guard ensemble === stack.ensemble1 else { return }
            batchSaves += 1
            stack.shouldFailMerge = true
        }
        await #expect(throws: EnsembleError.cancelled) { try await stack.syncEnsemble(stack.ensemble1) }
        stack.didMergeBlock = nil
        stack.shouldFailMerge = false
        #expect(batchSaves == 1)

        // The store holds part of the merge: more than before it, less than all of it.
        let partial = try committedState(at: stack.testStoreURL1, model: stack.model1)
        #expect(partial != before, "the stopped merge saved nothing, so the test shows nothing")
        #expect(partial != expected, "the stopped merge saved everything, so the test shows nothing")

        if relaunch {
            let reopened = try #require(stack.reopenEnsemble1())
            reopened.mergeBatchSizes = ["Parent": 2]
        }
        try await stack.syncChanges()
        #expect(try committedState(at: stack.testStoreURL1, model: stack.model1) == expected)
        #expect(try committedState(at: stack.testStoreURL2, model: stack.model2) == expected)

        // A replay of everything from the baseline changes nothing.
        stack.ensemble1.eventStore.needsFullIntegration = true
        try await stack.syncChanges()
        #expect(try committedState(at: stack.testStoreURL1, model: stack.model1) == expected)
        #expect(try committedState(at: stack.testStoreURL2, model: stack.model2) == expected)
    }
}
}

private final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(LoggingLevel, String)] = []
    func append(_ level: LoggingLevel, _ line: String) { lock.withLock { storage.append((level, line)) } }
    func all(_ level: LoggingLevel) -> [String] { lock.withLock { storage.filter { $0.0 == level }.map(\.1) } }
    func has(_ level: LoggingLevel, _ text: String) -> Bool { all(level).contains { $0.contains(text) } }
}
