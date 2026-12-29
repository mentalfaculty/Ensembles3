import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory

/// In the old store-file format (Ensembles 1; kept as a fallback import) an event file is a Core
/// Data store. These tests check that it is read and written on the queue of its managed object
/// context, and that the files stay the same.
///
/// Before this fix the contexts were main-queue contexts, used directly on the thread of the
/// sync. The main thread also works on such a context (when a store is added or removed), so
/// the two raced, and the process died now and then in `reset()` or `save()`.
@Suite("LegacyMigration file context", .serialized)
struct LegacyFileContextTests {

    // MARK: - Queue confinement

    #if os(macOS) && compiler(>=6.2)
    /// Core Data stops the process at the first use of a context off its queue when its
    /// concurrency assertion is on. The assertion is read once, before the first context
    /// is made, so this runs in a process of its own.
    @Test("Every use of the file context is on its queue", .disabled(if: isThreadSanitizerOn))
    func fileContextIsUsedOnItsQueue() async throws {
        await #expect(processExitsWith: .success) {
            UserDefaults.standard.register(defaults: ["com.apple.CoreData.ConcurrencyDebug": 1])
            // Off the main thread, as a sync is
            try await Task.detached {
                let source = try LegacyFileSource()
                let store = try source.importIntoNewStore(try source.exportFiles())
                #expect(try LegacyFileSource.rows(in: store) == LegacyFileSource.expectedRows)
                store.dismantle()
            }.value
        }
    }

    /// The test above proves nothing if the assertion did not come on. The same wrong use must
    /// stop a process with the assertion, and not one without it.
    @Test("The concurrency assertion stops a wrong use of a context", .disabled(if: isThreadSanitizerOn))
    func concurrencyAssertionStopsAMisuse() async throws {
        await #expect(processExitsWith: .failure) {
            UserDefaults.standard.register(defaults: ["com.apple.CoreData.ConcurrencyDebug": 1])
            try await LegacyFileContextTests.insertOffTheQueue()
        }
        // The new process gets the arguments of this one, and they can turn the assertion on
        guard !UserDefaults.standard.bool(forKey: "com.apple.CoreData.ConcurrencyDebug") else { return }
        await #expect(processExitsWith: .success) {
            try await LegacyFileContextTests.insertOffTheQueue()
        }
    }

    private static func insertOffTheQueue() async throws {
        let model = try #require(EventStore.loadEventStoreModel())
        await Task.detached {
            let context = NSManagedObjectContext(.privateQueue)
            context.persistentStoreCoordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
            _ = NSEntityDescription.insertNewObject(forEntityName: "CDEGlobalIdentifier", into: context)
        }.value
    }

    /// The new process of an exit test does not start under Thread Sanitizer.
    private static let isThreadSanitizerOn = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil
    #endif

    /// The condition of a real app: files are written and read in the background, while the
    /// main thread runs its run loop.
    @Test("Many files are written and read in the background while the main thread runs")
    func manyRoundTripsInTheBackground() async throws {
        let wrong = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    var wrong = 0
                    let source = try LegacyFileSource()
                    for _ in 0..<15 {
                        let store = try source.importIntoNewStore(try source.exportFiles())
                        if try LegacyFileSource.rows(in: store) != LegacyFileSource.expectedRows { wrong += 1 }
                        store.dismantle()
                        await MainActor.run {}
                    }
                    return wrong
                }
            }
            return try await group.reduce(0, +)
        }
        #expect(wrong == 0, "\(wrong) of 120 round trips lost or changed rows")
    }

    /// An app can hold its main thread for a long time. The import must not wait for it. This is
    /// the way of a sync: `CloudManager` downloads the two files and imports them.
    @Test("An import finishes while the main thread is blocked")
    @MainActor func importFinishesWithMainThreadBlocked() throws {
        let source = try LegacyFileSource()
        let files = try copiesOfPinnedFiles(for: source)
        let store = try source.newStore()
        let model = source.setup.testModel!

        let finished = DispatchSemaphore(value: 0)
        // A box and an explicit `@Sendable`: an older compiler does not accept a closure that
        // captures a mutable local, as a value sent to another task.
        let result = ImportResult()
        nonisolated(unsafe) let sendableModel = model
        Task.detached { @Sendable in
            do {
                let cloud = MemoryCloudFileSystem()
                try await cloud.createDirectory(atPath: "/test")
                for directory in ["events", "baselines", "data"] { try await cloud.createDirectory(atPath: "/test/\(directory)") }
                for (index, file) in files.enumerated() {
                    try await cloud.uploadLocalFile(atPath: file.path, toPath: "/test/events/9999999999_store-A_7_\(index + 1)of2.cdeevent")
                }
                let manager = CloudManager(eventStore: store, cloudFileSystem: cloud, managedObjectModel: sendableModel)
                try await manager.snapshotRemoteFiles()
                try await manager.importNewRemoteNonBaselineEvents()
                result.value = .success(try LegacyFileSource.rows(in: store))
            } catch {
                result.value = .failure(error)
            }
            finished.signal()
        }

        #expect(Thread.isMainThread)
        guard finished.wait(timeout: .now() + 30) == .success else {
            // Do not close the store here: that waits for the import, which waits for this thread
            Issue.record("The import waits for the main thread")
            return
        }
        defer { store.dismantle() }
        #expect(try result.value?.get() == LegacyFileSource.expectedRows)
    }

    @Test("An export and an import on the main thread finish")
    @MainActor func roundTripOnTheMainThread() throws {
        let source = try LegacyFileSource()
        let store = try source.importIntoNewStore(try source.exportFiles())
        defer { store.dismantle() }
        #expect(try LegacyFileSource.rows(in: store) == LegacyFileSource.expectedRows)
    }

    // MARK: - The files stay the same

    /// `Legacy Event Files` holds the two parts of one event, written by the exporter as it was
    /// before this fix.
    private func pinnedFiles() throws -> [URL] {
        try (1...2).map { part in
            try #require(Bundle.module.url(forResource: "part\(part)", withExtension: "cdeevent", subdirectory: "Integrator Test Fixtures/Legacy Event Files"))
        }
    }

    /// Core Data writes beside a store that it opens, so each test works on a copy.
    private func copiesOfPinnedFiles(for source: LegacyFileSource) throws -> [URL] {
        try pinnedFiles().map { url in
            let copy = URL(fileURLWithPath: source.setup.tempDirectory).appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        }
    }

    @Test("A file written before the fix imports to the same rows")
    func pinnedFilesImportToTheSameRows() throws {
        let source = try LegacyFileSource()
        let store = try source.importIntoNewStore(copiesOfPinnedFiles(for: source))
        defer { store.dismantle() }
        #expect(try LegacyFileSource.rows(in: store) == LegacyFileSource.expectedRows)
    }

    @Test("The exporter writes the same tables as before the fix")
    func exporterWritesTheSameTables() throws {
        let source = try LegacyFileSource()
        let pinned = try copiesOfPinnedFiles(for: source).map(LegacyFileSource.tables)
        let written = try source.exportFiles().map(LegacyFileSource.tables)
        try #require(pinned.count == 2 && written.count == 2)
        for (old, new) in zip(pinned, written) {
            // A data row, not only the table's own "CREATE TABLE" row
            #expect(old.contains { $0.hasPrefix("ZCDEOBJECTCHANGE Z_ENT=") })
            #expect(old == new)
        }
    }

    // MARK: - Errors

    @Test("A file with no event gives the same error, and leaves no rows")
    func fileWithoutEventGivesTheSameError() throws {
        let source = try LegacyFileSource()
        let url = URL(fileURLWithPath: source.setup.tempDirectory).appendingPathComponent("empty.cdeevent")
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: try #require(EventStore.loadEventStoreModel()))
        try coordinator.remove(try coordinator.addPersistentStore(type: .sqlite, at: url))

        let store = try source.newStore()
        defer { store.dismantle() }
        let importer = PersistentStoreEventImport(eventStore: store, importURLs: [url])
        let error = #expect(throws: NSError.self) { try importer.run() }
        #expect(error?.domain == EnsembleError.errorDomain)
        #expect(error?.code == EnsembleError.dataCorruptionDetected.rawValue)
        #expect(error?.localizedDescription == "Wrong number of events found in file. Should be single event. Events found: []")
        #expect(try store.fetchEvents(types: nil, persistentStoreIdentifier: nil).isEmpty)
    }

    @Test("A file that is no store gives the error of Core Data")
    func fileThatIsNoStoreGivesCoreDataError() throws {
        let source = try LegacyFileSource()
        let url = URL(fileURLWithPath: source.setup.tempDirectory).appendingPathComponent("broken.cdeevent")
        try Data("not a store, and long enough to be read as a header of one".utf8).write(to: url)
        let store = try source.newStore()
        defer { store.dismantle() }
        let importer = PersistentStoreEventImport(eventStore: store, importURLs: [url])
        let error = #expect(throws: NSError.self) { try importer.run() }
        #expect(error?.domain == NSCocoaErrorDomain)
        #expect(error?.code == NSFileReadCorruptFileError)
    }
}

/// What the detached import gave. Written once on the import's task, and read on the main thread
/// only after the semaphore says that the task ended.
private final class ImportResult: @unchecked Sendable {
    var value: Result<[String], Error>?
}

/// One event with a value of each kind, in an event store, and what must come out of its files.
struct LegacyFileSource {
    let setup: TestEventStoreSetup
    private let model: NSManagedObjectModel
    private let eventId: Int64

    init() throws {
        setup = try TestEventStoreSetup(useDiskTestStore: true, loadTestModel: true)
        // A copy: the test model is shared by all tests
        model = setup.testModel!.copy() as! NSManagedObjectModel
        // Three changes of Parent in batches of two make two files
        model.entitiesByName["Parent"]!.userInfo = [ModelUserInfoKeys.migrationBatchSize: "2"]

        let store = setup.eventStore
        let event = try store.insertEvent(uniqueIdentifier: "pinned-event", type: .merge, timestamp: 793742399.125, globalCount: 9_999_999_999, modelVersion: "{\"Parent\":\"hash\"}", modelVersionIdentifier: "v2")
        try store.insertRevision(persistentStoreIdentifier: "store-A", revisionNumber: 7, eventId: event.id, isEventRevision: true)
        try store.insertRevision(persistentStoreIdentifier: "store-B", revisionNumber: 3, eventId: event.id, isEventRevision: false)
        try store.insertRevision(persistentStoreIdentifier: "store-C", revisionNumber: 0, eventId: event.id, isEventRevision: false)

        func add(_ type: ObjectChangeType, _ entity: String, _ identifier: String, _ changes: [StoredPropertyChange]?, files: [String] = []) throws {
            let gid = try store.insertGlobalIdentifier(globalIdentifier: identifier, nameOfEntity: entity, storeURI: "x-coredata://store/\(entity)/p1")
            let change = try store.insertObjectChange(type: type, nameOfEntity: entity, eventId: event.id, globalIdentifierId: gid.id, propertyChanges: changes)
            for file in files { try store.insertDataFile(filename: file, objectChangeId: change.id) }
        }
        let attribute = PropertyChangeType.attribute.rawValue
        try add(.insert, "Parent", "parent-1", [
            StoredPropertyChange(type: attribute, propertyName: "string", value: .string("Grüße, 日本")),
            StoredPropertyChange(type: attribute, propertyName: "int", value: .int(42)),
            StoredPropertyChange(type: attribute, propertyName: "double", value: .double(1.5)),
            StoredPropertyChange(type: attribute, propertyName: "date", value: .date(793742399.123456789)),
            StoredPropertyChange(type: attribute, propertyName: "decimal", value: .decimal("99999.99999")),
            StoredPropertyChange(type: attribute, propertyName: "data", value: .data(Data([0, 1, 254, 255]))),
            StoredPropertyChange(type: attribute, propertyName: "infinity", value: .specialNumber("+inf")),
            StoredPropertyChange(type: attribute, propertyName: "nothing"),
            StoredPropertyChange(type: attribute, propertyName: "file", filename: "file-1"),
        ], files: ["file-1", "file-2"])
        try add(.update, "Parent", "parent-2", [
            StoredPropertyChange(type: PropertyChangeType.toOneRelationship.rawValue, propertyName: "one", relatedIdentifier: "child-1"),
            StoredPropertyChange(type: PropertyChangeType.toManyRelationship.rawValue, propertyName: "many", addedIdentifiers: ["child-1"], removedIdentifiers: ["child-2"]),
            StoredPropertyChange(type: PropertyChangeType.orderedToManyRelationship.rawValue, propertyName: "ordered", addedIdentifiers: ["child-1"], removedIdentifiers: [], movedIdentifiersByIndex: ["0": "child-1"]),
        ])
        try add(.delete, "Parent", "parent-3", nil)
        try add(.insert, "Child", "child-1", [])
        eventId = event.id
    }

    func exportFiles() throws -> [URL] {
        let exporter = try #require(PersistentStoreEventExport(eventStore: setup.eventStore, eventId: eventId, managedObjectModel: model))
        try exporter.run()
        return exporter.fileURLs
    }

    func newStore() throws -> EventStore {
        let directory = (setup.tempDirectory as NSString).appendingPathComponent("import_\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: (directory as NSString).appendingPathComponent("test"), withIntermediateDirectories: true)
        let store = try #require(EventStore(ensembleIdentifier: "test", pathToEventDataRootDirectory: directory))
        try store.prepareNewEventStore()
        return store
    }

    func importIntoNewStore(_ files: [URL]) throws -> EventStore {
        let store = try newStore()
        try PersistentStoreEventImport(eventStore: store, importURLs: files).run()
        return store
    }

    private static func text(_ value: StoredValue) -> String {
        if case .data(let data) = value { return data.base64EncodedString() }
        return "\(value)"
    }

    /// All that the import wrote, as sorted text. The order of the changes in a file is not
    /// fixed: they are a to-many relationship, which Core Data gives as a set.
    static func rows(in store: EventStore) throws -> [String] {
        var rows: [String] = []
        for event in try store.fetchEvents(types: nil, persistentStoreIdentifier: nil) {
            rows.append("event \(event.uniqueIdentifier) \(event.type) \(event.timestamp) \(event.globalCount) \(event.modelVersion ?? "-") \(event.modelVersionIdentifier ?? "-")")
            if let own = try store.fetchEventRevision(eventId: event.id) {
                rows.append("own \(own.persistentStoreIdentifier) \(own.revisionNumber)")
            }
            for other in try store.fetchOtherStoreRevisions(eventId: event.id) {
                rows.append("other \(other.persistentStoreIdentifier) \(other.revisionNumber)")
            }
            for change in try store.fetchObjectChanges(eventId: event.id) {
                let gid = try #require(try store.fetchGlobalIdentifier(id: change.globalIdentifierId))
                let name = "\(change.nameOfEntity) \(gid.globalIdentifier)"
                rows.append("change \(name) \(change.type) uri:\(gid.storeURI ?? "-") properties:\(change.propertyChangeValues.map { "\($0.count)" } ?? "-")")
                for p in change.propertyChangeValues ?? [] {
                    rows.append("property \(name) \(p.type) \(p.propertyName) \(p.value.map(text) ?? "-") file:\(p.filename ?? "-") to:\(p.relatedIdentifier ?? "-") +\(p.addedIdentifiers ?? []) -\(p.removedIdentifiers ?? []) moved:\(p.movedIdentifiersByIndex ?? [:])")
                }
                for file in try store.fetchDataFiles(objectChangeId: change.id) {
                    rows.append("file \(name) \(file.filename)")
                }
            }
        }
        return rows.sorted()
    }

    static let expectedRows: [String] = [
        "change Child child-1 insert uri:- properties:0",
        "change Parent parent-1 insert uri:- properties:9",
        "change Parent parent-2 update uri:- properties:3",
        "change Parent parent-3 delete uri:- properties:-",
        "event pinned-event merge 793742399.125 9999999999 {\"Parent\":\"hash\"} v2",
        "file Parent parent-1 file-1",
        "file Parent parent-1 file-2",
        "other store-B 3",
        "other store-C 0",
        "own store-A 7",
        "property Parent parent-1 0 data AAH+/w== file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 date date(793742399.1234568) file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 decimal decimal(\"99999.99999\") file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 double double(1.5) file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 file - file:file-1 to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 infinity specialNumber(\"+inf\") file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 int int(42) file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 nothing - file:- to:- +[] -[] moved:[:]",
        "property Parent parent-1 0 string string(\"Grüße, 日本\") file:- to:- +[] -[] moved:[:]",
        "property Parent parent-2 1 one - file:- to:child-1 +[] -[] moved:[:]",
        "property Parent parent-2 2 many - file:- to:- +[\"child-1\"] -[\"child-2\"] moved:[:]",
        "property Parent parent-2 3 ordered - file:- to:- +[\"child-1\"] -[] moved:[\"0\": \"child-1\"]",
    ].sorted()

    /// The rows of the Core Data tables of a file, as sorted text. Leaves out the row numbers
    /// and the references by row number, which Core Data gives out in no fixed order.
    static func tables(of file: URL) throws -> [String] {
        let database = try SQLiteDatabase(path: file.path)
        defer { database.close() }
        var rows: [String] = []
        for table in try database.query("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name LIKE 'ZCDE%' ORDER BY name") {
            let name = table[0].textValue!
            rows.append("\(name) \(table[1].textValue!)")
            let columns = try database.query("PRAGMA table_info(\(name))").map { $0[1].textValue! }
            let references = ["Z_PK", "ZGLOBALIDENTIFIER", "ZSTOREMODIFICATIONEVENT", "ZSTOREMODIFICATIONEVENTFOROTHERSTORES", "ZOBJECTCHANGE", "ZEVENTREVISION"]
            let kept = columns.filter { !references.contains($0) || (name == "ZCDEGLOBALIDENTIFIER" && $0 == "ZGLOBALIDENTIFIER") }
            for row in try database.query("SELECT \(kept.joined(separator: ", ")) FROM \(name)") {
                rows.append(name + " " + zip(kept, row).map { column, value in
                    "\(column)=\(value.blobValue.map(text(ofBlob:)) ?? "\(value)")"
                }.joined(separator: " "))
            }
        }
        return rows.sorted()
    }

    /// A blob as text that depends only on its content. A keyed archive is a binary property
    /// list, and macOS versions write the same list with different bytes, so it is given as an
    /// XML property list. Other blobs are given as base64.
    private static func text(ofBlob blob: Data) -> String {
        guard blob.starts(with: Data("bplist".utf8)),
              let list = try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil),
              let xml = try? PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
        else { return blob.base64EncodedString() }
        return String(decoding: xml, as: UTF8.self)
    }
}
