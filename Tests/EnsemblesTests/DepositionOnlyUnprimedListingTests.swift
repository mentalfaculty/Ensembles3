import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
import EnsemblesMemory
import EnsemblesEncrypted
#if Zip
import EnsemblesZip
#endif

// A backend may keep a listing of the cloud and bring it up to date only in
// `primeForActivity`. `CloudKitFileSystem` does: it loads the listing it saved in
// the event store folder at launch, answers `contentsOfDirectory` from it, and
// fetches what changed only when it is primed. That listing can lack files that
// are in the cloud:
//
// - It is saved after every page of a zone fetch. A kill (or a failed page, then a
//   relaunch) between two pages of a fetch from the start leaves a saved listing
//   that names only part of the cloud.
// - A file this device uploads is added only when the upload call returns its
//   answer. An upload that reached the server, but whose answer was lost, is in the
//   cloud and not in the listing. No kill and no relaunch is needed.
//
// A full sync primes first. A sync with `.cloudFileDepositionOnly` does not.
// Ensembles 2 did: its export steps depended on the snapshot step, which depended
// on the priming step, and it did not run the sweep of incomplete file sets at all
// in that mode.
//
// With such a listing, a multipart set of this device that is complete in the cloud
// reads as incomplete, and the sweep of this device's own incomplete sets deletes
// the files the listing names. The export then sends the whole set again, and
// CloudKit refuses a batch that mixes new files with files it already holds, so the
// cloud is left without the set. That is what happened up to 3.1.5.
//
// The sweep now asks the server about every file the listing lacks before it
// deletes anything (`CloudManager.removeLocallyProducedIncompleteRemoteFileSets`).
extension SyncTests {
@Suite("DepositionOnlyUnprimedListing", .serialized)
@MainActor
struct DepositionOnlyUnprimedListingTests {

    private let ensembleIdentifier = "com.ensembles.depositiononly"
    private let rootDir: String
    private let storeURL: URL
    private let modelURL: URL
    private let model: NSManagedObjectModel
    private let context: NSManagedObjectContext
    private let delegate = StubGlobalIDDelegate()

    /// The cloud itself. It outlives every launch of the device.
    private let cloud = MemoryCloudFileSystem()

    init() throws {
        let root = (NSTemporaryDirectory() as NSString).appendingPathComponent("CDEDepositionOnly_\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        rootDir = root

        modelURL = Bundle.module.url(forResource: "CDEStoreModificationEventTestsModel", withExtension: "momd")!
        model = TestModelCache.model(for: modelURL)!
        storeURL = URL(fileURLWithPath: (root as NSString).appendingPathComponent("store.sql"))
        let psc = NSPersistentStoreCoordinator(managedObjectModel: model)
        try psc.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: storeURL, options: nil)
        let ctx = NSManagedObjectContext(.mainQueue)
        ctx.persistentStoreCoordinator = psc
        context = ctx
    }

    private func tearDown(_ ensembles: CoreDataEnsemble...) {
        for ensemble in ensembles { ensemble.dismantle() }
        context.performAndWait {
            context.reset()
            if let store = context.persistentStoreCoordinator?.persistentStores.first {
                try? context.persistentStoreCoordinator?.remove(store)
            }
        }
        try? FileManager.default.removeItem(atPath: rootDir)
    }

    /// One launch of the app: a new file system object and a new ensemble, on the
    /// same store, the same event data and the same cloud.
    private func launch(savedListingLacks hidden: Set<String> = [], wrapper: ListingWrapper? = nil) -> (CoreDataEnsemble, SavedListingFileSystem) {
        let fs = SavedListingFileSystem(cloud: cloud, savedListingLacks: hidden)
        let ensemble = CoreDataEnsemble(
            ensembleIdentifier: ensembleIdentifier,
            persistentStoreURL: storeURL,
            persistentStoreOptions: nil,
            managedObjectModelURL: modelURL,
            managedObjectModel: model,
            cloudFileSystem: wrapper?.wrap(fs) ?? fs,
            localDataRootDirectoryURL: URL(fileURLWithPath: (rootDir as NSString).appendingPathComponent("eventData"))
        )!
        ensemble.delegate = delegate
        return (ensemble, fs)
    }

    private var eventsDirectory: String { "/\(ensembleIdentifier)/events" }

    private func cloudEventFilenames() async throws -> Set<String> {
        Set(try await cloud.contentsOfDirectory(atPath: eventsDirectory).map(\.name))
    }

    /// A save that becomes one event of several files.
    private func saveLargeChange() throws {
        for _ in 0..<500 {
            NSEntityDescription.insertNewObject(forEntityName: "BatchParent", into: context)
        }
        try context.save()
    }

    /// The names of every file of this device's multipart event, and which of them
    /// the cloud holds now.
    private func multipartEvent() async throws -> (parts: [String], inCloud: Set<String>) {
        let names = try await cloudEventFilenames()
        let sets = EventFileSet.eventFileSets(forFilenames: names, containingBaselines: false)
        let multipart = try #require(sets.first { $0.totalNumberOfParts > 1 }, "the test needs an event of more than one file; cloud holds \(names.sorted())")
        let parts = multipart.allPreferredFilenames
        return (parts, names.intersection(parts))
    }

    /// First launch: the device attaches and uploads one event that needs several
    /// files. Returns the names of that event's files, all of them in the cloud.
    private func uploadMultipartEvent() async throws -> [String] {
        let (ensemble, _) = launch()
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()
        try await ensemble.sync()
        ensemble.dismantle()

        let event = try await multipartEvent()
        try #require(event.inCloud.count == event.parts.count)
        return event.parts
    }

    /// The saved listing of the second launch: everything in the cloud but the last
    /// file of the multipart event, as after a kill between two pages of a fetch.
    private func hiddenPath(for parts: [String]) -> Set<String> {
        [eventsDirectory + "/" + parts.last!]
    }

    /// One launch, no kill. The device uploads its multipart event in batches of 4.
    /// The last batch reaches the cloud, but its answer is lost: the file system
    /// does not add those files to its listing, and the sync fails. The event is
    /// complete in the cloud; the listing names 8 of its 10 files.
    ///
    /// On CloudKit a batch holds 30 files, so there this needs an event (or a run of
    /// events) of more than 30 files.
    private func uploadMultipartEventAndLoseTheLastAnswer() async throws -> (CoreDataEnsemble, SavedListingFileSystem, [String]) {
        let (ensemble, fs) = launch()
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()

        fs.fileUploadMaximumBatchSize = 4
        fs.loseUploadAnswersAfter = 8
        await #expect(throws: (any Error).self) { try await ensemble.sync() }
        fs.loseUploadAnswersAfter = nil

        let event = try await multipartEvent()
        try #require(event.inCloud.count == event.parts.count, "every file of the event must be in the cloud before the sync under test")
        try #require(fs.pathsNotInListing.count == 2, "the listing must lack the files of the batch whose answer was lost")
        return (ensemble, fs, event.parts)
    }

    /// One launch, no kill. The upload really stops after the first batch of 4, so
    /// the cloud holds 4 of the event's files, and the listing says so.
    private func uploadHalfOfAMultipartEvent() async throws -> (CoreDataEnsemble, SavedListingFileSystem, [String]) {
        let (ensemble, fs) = launch()
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()

        fs.fileUploadMaximumBatchSize = 4
        fs.failUploadsAfter = 4
        await #expect(throws: (any Error).self) { try await ensemble.sync() }
        fs.failUploadsAfter = nil

        let event = try await multipartEvent()
        try #require(event.inCloud.count == 4, "the cloud must hold only the first batch of the event")
        try #require(fs.pathsNotInListing.isEmpty)
        // Other files in a later upload move the batch borders. One batch for the
        // whole event stands for that: it mixes files the cloud holds with new ones.
        fs.fileUploadMaximumBatchSize = 10
        return (ensemble, fs, event.parts)
    }

    /// One launch, no kill. Batch 1 (4 files) is uploaded. Batch 2 (4 files) reaches
    /// the cloud but its answer is lost, and the sync stops there, so batch 3 is
    /// never sent. The cloud holds 8 of the 10 files; the listing names 4.
    private func uploadPartOfAMultipartEventAndLoseAnAnswer() async throws -> (CoreDataEnsemble, SavedListingFileSystem, [String]) {
        let (ensemble, fs) = launch()
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()

        fs.fileUploadMaximumBatchSize = 4
        fs.loseUploadAnswersAfter = 4
        await #expect(throws: (any Error).self) { try await ensemble.sync() }
        fs.loseUploadAnswersAfter = nil

        let event = try await multipartEvent()
        try #require(event.inCloud.count == 8)
        try #require(fs.pathsNotInListing.count == 4)
        fs.fileUploadMaximumBatchSize = 10
        return (ensemble, fs, event.parts)
    }

    private var baselinesDirectory: String { "/\(ensembleIdentifier)/baselines" }

    private func cloudBaselineFilenames() async throws -> Set<String> {
        Set(try await cloud.contentsOfDirectory(atPath: baselinesDirectory).map(\.name))
    }

    /// First launch: the store holds 500 objects when the device attaches, so its
    /// baseline needs several files. Returns their names, all of them in the cloud.
    private func uploadMultipartBaseline() async throws -> [String] {
        try saveLargeChange()
        let (ensemble, _) = launch()
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        ensemble.dismantle()

        let names = try await cloudBaselineFilenames()
        let sets = EventFileSet.eventFileSets(forFilenames: names, containingBaselines: true)
        let multipart = try #require(sets.first { $0.totalNumberOfParts > 1 }, "the test needs a baseline of more than one file; cloud holds \(names.sorted())")
        try #require(multipart.hasAllParts)
        return multipart.allPreferredFilenames
    }

    /// First launch: two saves, each an event of several files, both in the cloud.
    /// Returns the file names of each event, the earlier event first.
    private func uploadTwoMultipartEvents() async throws -> ([String], [String]) {
        let (ensemble, _) = launch()
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()
        try await ensemble.sync()
        try saveLargeChange()
        try await ensemble.sync()
        ensemble.dismantle()

        let names = try await cloudEventFilenames()
        let sets = EventFileSet.eventFileSets(forFilenames: names, containingBaselines: false)
            .filter { $0.totalNumberOfParts > 1 }
            .sorted { $0.globalCount < $1.globalCount }
        try #require(sets.count == 2, "the test needs two events of more than one file; cloud holds \(names.sorted())")
        try #require(sets.allSatisfy { $0.hasAllParts })
        return (sets[0].allPreferredFilenames, sets[1].allPreferredFilenames)
    }

    /// A second device attaches to the same cloud and syncs. Returns how many of the
    /// first device's objects it has then.
    private func objectCountOnASecondDevice(cloudFileSystem: (any CloudFileSystem)? = nil) async throws -> Int {
        let url = URL(fileURLWithPath: (rootDir as NSString).appendingPathComponent("store2.sql"))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url, options: nil)
        let secondContext = NSManagedObjectContext(.mainQueue)
        secondContext.persistentStoreCoordinator = coordinator
        let second = CoreDataEnsemble(
            ensembleIdentifier: ensembleIdentifier,
            persistentStoreURL: url,
            persistentStoreOptions: nil,
            managedObjectModelURL: modelURL,
            managedObjectModel: model,
            cloudFileSystem: cloudFileSystem ?? cloud,
            localDataRootDirectoryURL: URL(fileURLWithPath: (rootDir as NSString).appendingPathComponent("eventData2"))
        )!
        let secondDelegate = StubGlobalIDDelegate()
        second.delegate = secondDelegate
        try await second.attachPersistentStore()
        try await second.sync()
        try await second.sync()
        secondContext.reset()
        let count = try secondContext.count(for: NSFetchRequest<NSManagedObject>(entityName: "BatchParent"))
        second.dismantle()
        withExtendedLifetime(secondDelegate) {}
        try coordinator.remove(store)
        return count
    }

    private func eventConfirmations(_ fs: SavedListingFileSystem) -> [String] {
        fs.confirmedPaths.filter { $0.hasPrefix(eventsDirectory + "/") }
    }

    /// No file of the event was deleted, and the cloud holds all of them.
    private func expectEventIsWhole(_ parts: [String], _ fs: SavedListingFileSystem, ignoringFirstRemovals skipped: Int = 0) async throws {
        let ownPaths = Set(parts.map { eventsDirectory + "/" + $0 })
        let removedOwn = fs.removedPaths.dropFirst(skipped).filter { ownPaths.contains($0) }
        #expect(removedOwn.isEmpty, "the sync deleted \(removedOwn.count) of \(parts.count) files of an event that was complete in the cloud; calls: \(fs.calls)")
        let missing = Set(parts).subtracting(try await cloudEventFilenames())
        #expect(missing.isEmpty, "the cloud lacks \(missing.count) of \(parts.count) files of the event: \(missing.sorted())")
    }

    // MARK: - A listing that lacks files the cloud holds

    @Test("After a kill between fetch pages, a deposition-only sync leaves this device's complete event in the cloud")
    func depositionOnlySyncWithAPartialSavedListingLeavesTheEventWhole() async throws {
        let parts = try await uploadMultipartEvent()
        let (ensemble, fs) = launch(savedListingLacks: hiddenPath(for: parts))
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(fs.calls.contains("contentsOfDirectory"), "the sync never read the listing")
        try await expectEventIsWhole(parts, fs)
    }

    @Test("After an upload whose answer was lost, a deposition-only sync leaves the complete event in the cloud")
    func depositionOnlySyncAfterALostUploadAnswerLeavesTheEventWhole() async throws {
        let (ensemble, fs, parts) = try await uploadMultipartEventAndLoseTheLastAnswer()
        defer { tearDown(ensemble) }
        let removedBefore = fs.removedPaths.count

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        try await expectEventIsWhole(parts, fs, ignoringFirstRemovals: removedBefore)
    }

    /// Priming is not a cure by itself. `CloudKitFileSystem` says of its own listing
    /// that the zone fetch reports a write of this device only once CloudKit serves
    /// it back. Until then a full sync reads the same incomplete listing.
    @Test("After an upload whose answer was lost, a full sync whose priming does not yet report it leaves the complete event in the cloud")
    func fullSyncAfterALostUploadAnswerLeavesTheEventWholeWhenPrimingLags() async throws {
        let (ensemble, fs, parts) = try await uploadMultipartEventAndLoseTheLastAnswer()
        defer { tearDown(ensemble) }
        let removedBefore = fs.removedPaths.count
        fs.primingLags = true

        await #expect(throws: Never.self) { try await ensemble.sync() }

        try await expectEventIsWhole(parts, fs, ignoringFirstRemovals: removedBefore)
    }

    @Test("A deposition-only sync sends nothing when the cloud holds everything")
    func depositionOnlySyncSendsNothingWhenTheCloudIsComplete() async throws {
        let parts = try await uploadMultipartEvent()
        let (ensemble, fs) = launch(savedListingLacks: hiddenPath(for: parts))
        defer { tearDown(ensemble) }

        try await ensemble.sync(options: .cloudFileDepositionOnly)

        #expect(fs.calls.contains("contentsOfDirectory"), "the sync never read the listing")
        #expect(fs.uploadAttempts.isEmpty, "the sync sent \(fs.uploadAttempts.count) files the cloud already held")
    }

    // MARK: - A real half upload is still finished

    /// The sweep of this device's own incomplete sets is there for this: the files
    /// of a broken upload must go before the whole set is sent again, or CloudKit
    /// refuses the batch.
    @Test("A deposition-only sync finishes an upload that stopped half way")
    func depositionOnlySyncFinishesAHalfUpload() async throws {
        let (ensemble, fs, parts) = try await uploadHalfOfAMultipartEvent()
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(Set(parts).isSubset(of: try await cloudEventFilenames()), "the event is still incomplete in the cloud; calls: \(fs.calls)")
    }

    @Test("A full sync finishes an upload that stopped half way")
    func fullSyncFinishesAHalfUpload() async throws {
        let (ensemble, fs, parts) = try await uploadHalfOfAMultipartEvent()
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync() }

        #expect(Set(parts).isSubset(of: try await cloudEventFilenames()), "the event is still incomplete in the cloud; calls: \(fs.calls)")
    }

    /// The upload stopped in a worse way: the cloud holds files the listing does
    /// not name, and lacks others. Every file the cloud holds must go before the set
    /// is sent again, the unlisted ones too.
    @Test("A deposition-only sync finishes an upload that lost an answer and then stopped")
    func depositionOnlySyncFinishesAHalfUploadWithUnlistedFiles() async throws {
        let (ensemble, fs, parts) = try await uploadPartOfAMultipartEventAndLoseAnAnswer()
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(Set(parts).isSubset(of: try await cloudEventFilenames()), "the event is still incomplete in the cloud; calls: \(fs.calls)")
    }

    /// The file the server lacks has a lower part number than a file the server
    /// holds but the listing does not name. The sweep must ask about every file the
    /// listing lacks, not stop at the first "not there": the unlisted file must go
    /// too, or the upload of the whole set is refused.
    @Test("A set that is really incomplete is removed whole, also a file the listing does not name")
    func aReallyIncompleteSetIsRemovedWholeWithItsUnlistedFiles() async throws {
        let parts = try await uploadMultipartEvent()
        try #require(parts.count == 10)
        let absent = eventsDirectory + "/" + parts[1]      // part 2: gone from the cloud
        let unlisted = eventsDirectory + "/" + parts[8]    // part 9: in the cloud, not in the listing
        try await cloud.removeItem(atPath: absent)
        let (ensemble, fs) = launch(savedListingLacks: [unlisted])
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(fs.removedPaths.contains(unlisted), "the unlisted file of the incomplete set was left in the cloud")
        #expect(Set(fs.removedPaths).count == 9, "the sweep must remove the 9 files the cloud held; removed \(fs.removedPaths.count)")
        #expect(Set(parts).isSubset(of: try await cloudEventFilenames()), "the event is still incomplete in the cloud; calls: \(fs.calls)")
    }

    // MARK: - Through a wrapper

    /// An app can wrap its backend: Zip around CloudKit is common. A wrapper stores every
    /// file at another path than the one the engine names. So the check with the server
    /// must be about the stored path, and the removal must remove the stored path.
    /// Here the wrapper is around the model file system, as it is around CloudKit in an app.
    enum ListingWrapper: String, Sendable, CustomTestStringConvertible {
        case zip, encrypted

        static var available: [ListingWrapper] {
            #if Zip
            [.zip, .encrypted]
            #else
            [.encrypted]
            #endif
        }

        var testDescription: String { rawValue }

        static var vault: VaultInfo { VaultInfo(password: "a test password")! }

        func wrap(_ inner: any CloudFileSystem) -> any CloudFileSystem {
            switch self {
            case .zip:
                #if Zip
                return ZipCloudFileSystem(cloudFileSystem: inner)
                #else
                preconditionFailure("the Zip trait is off")
                #endif
            case .encrypted:
                return EncryptedCloudFileSystem(cloudFileSystem: inner, vaultInfo: Self.vault)
            }
        }

        /// Where the wrapper stores the file that the engine names `path`.
        func storedPath(_ path: String) -> String {
            switch self {
            case .zip: return path + ".cdezip"
            case .encrypted: return (Self.vault.passwordDependentPath as NSString).appendingPathComponent(path) + ".cdecrypt"
            }
        }
    }

    /// First launch through a wrapper: the device attaches and uploads one event that
    /// needs several files. Returns the names the engine gives them, and the paths the
    /// wrapper stored them at. The cloud holds every one of those paths.
    private func uploadMultipartEvent(through wrapper: ListingWrapper) async throws -> (parts: [String], stored: [String]) {
        let (ensemble, _) = launch(wrapper: wrapper)
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()
        try await ensemble.sync()
        ensemble.dismantle()

        let names = Set(try await wrapper.wrap(cloud).contentsOfDirectory(atPath: eventsDirectory).map(\.name))
        let sets = EventFileSet.eventFileSets(forFilenames: names, containingBaselines: false)
        let multipart = try #require(sets.first { $0.totalNumberOfParts > 1 }, "the test needs an event of more than one file; the wrapper lists \(names.sorted())")
        try #require(multipart.hasAllParts)
        let parts = multipart.allPreferredFilenames
        let stored = parts.map { wrapper.storedPath(eventsDirectory + "/" + $0) }
        for path in stored {
            try #require(try await cloud.fileExists(atPath: path).exists, "the wrapper did not store \(path): the test would not go through the wrapper")
        }
        return (parts, stored)
    }

    private func cloudHolds(_ paths: [String]) async throws -> [String] {
        var held: [String] = []
        for path in paths where try await cloud.fileExists(atPath: path).exists { held.append(path) }
        return held
    }

    @Test("Through a wrapper, a deposition-only sync leaves a complete event in the cloud when the listing lacks one of its files",
          arguments: ListingWrapper.available)
    func depositionOnlySyncThroughAWrapperLeavesTheEventWhole(wrapper: ListingWrapper) async throws {
        let (parts, stored) = try await uploadMultipartEvent(through: wrapper)
        let hidden = stored.last!
        let (ensemble, fs) = launch(savedListingLacks: [hidden], wrapper: wrapper)
        defer { tearDown(ensemble) }
        // The engine sees the set as incomplete: the listing through the wrapper lacks the file.
        let listed = Set(try await wrapper.wrap(fs).contentsOfDirectory(atPath: eventsDirectory).map(\.name))
        try #require(!listed.contains(parts.last!) && listed.isSuperset(of: parts.dropLast()))

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        // One question, and it is about the stored path.
        #expect(fs.confirmedPaths.filter { $0.contains("/events/") } == [hidden])
        let removed = Set(fs.removedPaths).intersection(stored)
        #expect(removed.isEmpty, "the sync deleted \(removed.count) of \(stored.count) files of an event that was complete in the cloud")
        #expect(fs.uploadAttempts.isEmpty, "the sync sent \(fs.uploadAttempts.count) files the cloud already held")
        #expect(try await cloudHolds(stored) == stored)
    }

    @Test("Through a wrapper, a set that is really incomplete is removed whole and sent again",
          arguments: ListingWrapper.available)
    func aReallyIncompleteSetThroughAWrapperIsCompleted(wrapper: ListingWrapper) async throws {
        let (parts, stored) = try await uploadMultipartEvent(through: wrapper)
        try #require(parts.count == 10)
        let absent = stored[1]      // part 2: gone from the cloud
        let unlisted = stored[8]    // part 9: in the cloud, not in the listing
        try await cloud.removeItem(atPath: absent)
        let (ensemble, fs) = launch(savedListingLacks: [unlisted], wrapper: wrapper)
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        // The server was asked about the stored path of both files the listing lacked.
        #expect(Set(fs.confirmedPaths).isSuperset(of: [absent, unlisted]), "asked: \(fs.confirmedPaths)")
        // The 9 files the cloud held were removed at their stored paths, the unlisted one too.
        let heldBefore = Set(stored).subtracting([absent])
        #expect(Set(fs.removedPaths).isSuperset(of: heldBefore), "not removed: \(heldBefore.subtracting(fs.removedPaths).sorted())")
        // Then the whole set was sent again, and another device reads it through the same wrapper.
        #expect(Set(fs.uploadedPaths).isSuperset(of: stored))
        #expect(try await cloudHolds(stored) == stored)
        #expect(try await objectCountOnASecondDevice(cloudFileSystem: wrapper.wrap(cloud)) == 500)
    }

    // MARK: - A baseline

    /// The same fault for a baseline of several files. A baseline that the cloud
    /// loses leaves every other device with nothing to start from.
    @Test("After a kill between fetch pages, a deposition-only sync leaves this device's complete baseline in the cloud")
    func depositionOnlySyncKeepsACompleteBaseline() async throws {
        let parts = try await uploadMultipartBaseline()
        let (ensemble, fs) = launch(savedListingLacks: [baselinesDirectory + "/" + parts.last!])
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(fs.listingsFromOutOfDateListing > 0, "the sync must read the listing that lacks the file, or this test proves nothing")
        #expect(fs.removedPaths.isEmpty, "the sync deleted \(fs.removedPaths.count) files: \(fs.removedPaths)")
        #expect(Set(parts).isSubset(of: try await cloudBaselineFilenames()), "the cloud lacks files of the baseline")
        #expect(fs.uploadAttempts.isEmpty, "the sync sent \(fs.uploadAttempts)")
    }

    /// A baseline upload that really stopped half way is still removed, and the
    /// baseline is then sent whole.
    @Test("A deposition-only sync finishes a baseline upload that stopped half way")
    func depositionOnlySyncFinishesAHalfUploadedBaseline() async throws {
        let parts = try await uploadMultipartBaseline()
        try await cloud.removeItem(atPath: baselinesDirectory + "/" + parts[1])
        let (ensemble, fs) = launch()
        defer { tearDown(ensemble) }

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(Set(fs.removedPaths).count == parts.count - 1, "the sweep must remove the files the cloud held; removed \(fs.removedPaths)")
        #expect(Set(parts).isSubset(of: try await cloudBaselineFilenames()), "the baseline is still incomplete in the cloud; calls: \(fs.calls)")
    }

    // MARK: - A check that fails

    private func eventPaths(_ parts: [String]) -> Set<String> {
        Set(parts.map { eventsDirectory + "/" + $0 })
    }

    /// Offline, a timeout, a busy server: the check has no answer. Only a clear
    /// "not there" allows the cleanup, so the sweep deletes nothing. It does not
    /// count the event as complete either: the export still sends it. The cloud
    /// holds every file, so that upload writes nothing.
    @Test("When the check with the server fails, the sync deletes nothing and counts nothing as complete")
    func aFailedCheckDeletesNothing() async throws {
        let parts = try await uploadMultipartEvent()
        let (ensemble, fs) = launch(savedListingLacks: hiddenPath(for: parts))
        defer { tearDown(ensemble) }

        fs.failEventConfirmationsAfter = 0
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(eventConfirmations(fs).count == 1, "the sweep must ask the server, or this test proves nothing")
        #expect(fs.removedPaths.isEmpty, "a sync whose check failed deleted \(fs.removedPaths)")
        try await expectEventIsWhole(parts, fs)
        #expect(Set(fs.uploadAttempts) == eventPaths(parts), "an event whose check failed must not count as complete: the export sends it")
        #expect(fs.uploadedPaths.isEmpty, "the cloud held every file; the upload must write nothing")

        fs.failEventConfirmationsAfter = nil
        try await ensemble.sync(options: .cloudFileDepositionOnly)
        try await expectEventIsWhole(parts, fs)
    }

    /// The first check answers "it is there"; the second has no answer.
    @Test("When some checks answer and a later one fails, the sync deletes nothing and counts nothing as complete")
    func aCheckThatFailsAfterOthersAnsweredDeletesNothing() async throws {
        let parts = try await uploadMultipartEvent()
        let lacking = Set(parts.suffix(3).map { eventsDirectory + "/" + $0 })
        let (ensemble, fs) = launch(savedListingLacks: lacking)
        defer { tearDown(ensemble) }

        fs.failEventConfirmationsAfter = 1
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(eventConfirmations(fs).count == 2, "one check must answer and the next must fail; asked: \(eventConfirmations(fs))")
        #expect(fs.removedPaths.isEmpty, "a sync whose check failed deleted \(fs.removedPaths)")
        try await expectEventIsWhole(parts, fs)
        #expect(Set(fs.uploadAttempts) == eventPaths(parts), "an event whose check failed must not count as complete: the export sends it")
        #expect(fs.uploadedPaths.isEmpty)
    }

    /// The first check answers "not there", so the set is known to be incomplete.
    /// The second has no answer. Still nothing is deleted in this sync: the results
    /// are applied only after the last check. The export sends the event; this
    /// cloud refuses the mixed batch, so the sync fails with nothing changed. With
    /// the server back, the next sync cleans up and sends the event whole.
    @Test("When a check fails after a not-there answer, the sync deletes nothing")
    func aCheckThatFailsAfterANotThereAnswerDeletesNothing() async throws {
        let (ensemble, fs, parts) = try await uploadHalfOfAMultipartEvent()
        defer { tearDown(ensemble) }
        let removedBefore = fs.removedPaths.count
        let inCloudBefore = try await cloudEventFilenames()

        fs.failEventConfirmationsAfter = 1
        await #expect(throws: SavedListingFileSystem.BatchRefused.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(eventConfirmations(fs).count == 2)
        #expect(fs.removedPaths.count == removedBefore, "a sync whose check failed deleted \(fs.removedPaths.dropFirst(removedBefore))")
        #expect(try await cloudEventFilenames() == inCloudBefore)

        fs.failEventConfirmationsAfter = nil
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }
        #expect(Set(parts).isSubset(of: try await cloudEventFilenames()), "the event is still incomplete in the cloud; calls: \(fs.calls)")
    }

    /// A file system that an app wrote itself may throw from its existence check
    /// when the file is not there, where it should answer "not there". For it the
    /// check never answers for a half upload. The sync must still work: nothing is
    /// deleted, and the export, which writes over the files the cloud holds,
    /// completes the event.
    @Test("A file system whose check throws for a missing file still finishes a half upload")
    func aFileSystemWhoseCheckThrowsForAMissingFileStillSyncs() async throws {
        let (ensemble, fs, parts) = try await uploadHalfOfAMultipartEvent()
        defer { tearDown(ensemble) }
        fs.existenceCheckThrowsForAMissingFile = true
        fs.uploadsWriteOverHeldFiles = true
        let removedBefore = fs.removedPaths.count

        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(!eventConfirmations(fs).isEmpty, "the sweep must ask, or this test proves nothing")
        #expect(fs.removedPaths.count == removedBefore, "the sync deleted \(fs.removedPaths.dropFirst(removedBefore))")
        #expect(Set(parts).isSubset(of: try await cloudEventFilenames()), "the event is still incomplete in the cloud; calls: \(fs.calls)")

        // The event is complete now, so the next sync has nothing to ask.
        let asked = eventConfirmations(fs).count
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }
        #expect(eventConfirmations(fs).count == asked)
    }

    /// Two events of this device look incomplete. The server answers for the earlier
    /// one ("it is there"), which the sweep asks about first, and not for the later
    /// one. No answer is used: nothing is deleted, and neither event counts as complete.
    @Test("When the check fails for one of two events, neither is deleted and neither counts as complete")
    func aFailedCheckForOneOfTwoEventsLeavesBoth() async throws {
        let (first, second) = try await uploadTwoMultipartEvents()
        let lackingOfFirst = eventsDirectory + "/" + first.last!
        let lackingOfSecond = eventsDirectory + "/" + second.last!
        let (ensemble, fs) = launch(savedListingLacks: [lackingOfFirst, lackingOfSecond])
        defer { tearDown(ensemble) }

        fs.failConfirmations(forPaths: [lackingOfSecond])
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(eventConfirmations(fs) == [lackingOfFirst, lackingOfSecond], "the sweep must ask about the earlier event first and then about the later one, or this test proves nothing")
        #expect(fs.removedPaths.isEmpty, "a sync whose check failed deleted \(fs.removedPaths)")
        try await expectEventIsWhole(first, fs)
        try await expectEventIsWhole(second, fs)
        #expect(eventPaths(first).isSubset(of: Set(fs.uploadAttempts)), "the event the server answered for must not count as complete while another check failed")
        #expect(eventPaths(second).isSubset(of: Set(fs.uploadAttempts)))
        #expect(fs.uploadedPaths.isEmpty, "the cloud held every file; the uploads must write nothing")
    }

    @Test("When the check fails for a baseline, the sync deletes nothing")
    func aFailedCheckForABaselineDeletesNothing() async throws {
        let parts = try await uploadMultipartBaseline()
        let lacking = baselinesDirectory + "/" + parts.last!
        let (ensemble, fs) = launch(savedListingLacks: [lacking])
        defer { tearDown(ensemble) }

        fs.failConfirmations(forPaths: [lacking])
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(fs.confirmedPaths.contains(lacking), "the sweep must ask, or this test proves nothing")
        #expect(fs.removedPaths.isEmpty, "a sync whose check failed deleted \(fs.removedPaths)")
        #expect(Set(parts).isSubset(of: try await cloudBaselineFilenames()), "the cloud lacks files of the baseline")
        #expect(fs.uploadedPaths.isEmpty, "the cloud held every file; the upload must write nothing")
    }

    /// A cancelled check is not "no answer": the sync stops there.
    @Test("A cancelled check stops the sync, and nothing is deleted or sent")
    func aCancelledCheckStopsTheSync() async throws {
        let parts = try await uploadMultipartEvent()
        let lacking = hiddenPath(for: parts)
        let (ensemble, fs) = launch(savedListingLacks: lacking)
        defer { tearDown(ensemble) }

        fs.failConfirmations(forPaths: lacking, with: CancellationError())
        await #expect(throws: EnsembleError.cancelled) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(fs.removedPaths.isEmpty)
        #expect(fs.uploadAttempts.isEmpty, "a cancelled sync sent \(fs.uploadAttempts)")
        try await expectEventIsWhole(parts, fs)
    }

    /// The check fails, and the upload that follows works, with the same batch
    /// borders as the upload that stopped. The cloud keeps the files of the first
    /// export run and gets the rest from the second. Both runs must split the event
    /// the same way, or the event in the cloud lacks changes. A second device reads it.
    @Test("An event completed by a second export run, after a failed check, is whole for another device")
    func anEventCompletedByASecondExportRunIsWhole() async throws {
        let (ensemble, fs) = launch()
        defer { tearDown(ensemble) }
        try await ensemble.attachPersistentStore()
        try await ensemble.sync()
        try saveLargeChange()
        fs.fileUploadMaximumBatchSize = 4
        fs.failUploadsAfter = 4
        await #expect(throws: (any Error).self) { try await ensemble.sync() }
        fs.failUploadsAfter = nil
        let event = try await multipartEvent()
        try #require(event.inCloud.count == 4, "the cloud must hold only the first batch of the event")
        let removedBefore = fs.removedPaths.count
        let writtenBefore = fs.uploadedPaths.count

        fs.failEventConfirmationsAfter = 0
        await #expect(throws: Never.self) { try await ensemble.sync(options: .cloudFileDepositionOnly) }

        #expect(fs.removedPaths.count == removedBefore, "the sync deleted \(fs.removedPaths.dropFirst(removedBefore))")
        let writtenNow = Set(fs.uploadedPaths.dropFirst(writtenBefore)).intersection(eventPaths(event.parts))
        #expect(writtenNow == eventPaths(event.parts).subtracting(eventPaths(Array(event.inCloud))), "the second run must add only the files the cloud lacked")
        #expect(Set(event.parts).isSubset(of: try await cloudEventFilenames()))
        #expect(try await objectCountOnASecondDevice() == 500, "the event in the cloud, made of two export runs, lacks changes")
    }

    // MARK: - The cost of the check

    @Test("The sweep asks the server once for each file the listing lacks, and not at all when no set looks incomplete")
    func theSweepAsksOncePerFileTheListingLacks() async throws {
        // Nothing looks incomplete: no check.
        let parts = try await uploadMultipartEvent()
        let (complete, completeFS) = launch()
        try await complete.sync(options: .cloudFileDepositionOnly)
        try await complete.sync()
        #expect(eventConfirmations(completeFS).isEmpty, "a sync with a complete listing asked the server: \(eventConfirmations(completeFS))")
        complete.dismantle()

        // The listing lacks 3 files of one event: 3 checks, each asked once.
        let lacking = Set(parts.suffix(3).map { eventsDirectory + "/" + $0 })
        let (ensemble, fs) = launch(savedListingLacks: lacking)
        defer { tearDown(ensemble) }
        try await ensemble.sync(options: .cloudFileDepositionOnly)
        #expect(Set(eventConfirmations(fs)) == lacking)
        #expect(eventConfirmations(fs).count == 3)

        // The answers corrected the listing, so the next sync asks nothing.
        try await ensemble.sync(options: .cloudFileDepositionOnly)
        #expect(eventConfirmations(fs).count == 3)
    }

    // MARK: - Controls

    /// The same launch and the same saved listing, with a full sync: it primes
    /// first, so nothing is deleted and nothing is sent again. This passes before
    /// any fix, and shows the tests above fail for the option, not the setup.
    @Test("A full sync with the same saved listing primes first, deletes nothing and sends nothing")
    func fullSyncWithTheSameSavedListingIsHarmless() async throws {
        let parts = try await uploadMultipartEvent()
        let (ensemble, fs) = launch(savedListingLacks: hiddenPath(for: parts))
        defer { tearDown(ensemble) }

        try await ensemble.sync()

        let calls = fs.calls
        let primed = try #require(calls.firstIndex(of: "primeForActivity"), "the full sync never primed")
        let listed = try #require(calls.firstIndex(of: "contentsOfDirectory"), "the full sync never read the listing")
        #expect(primed < listed)
        #expect(fs.listingsFromOutOfDateListing == 0)
        #expect(fs.uploadAttempts.isEmpty)
        try await expectEventIsWhole(parts, fs)
    }

    /// The file system double does hide the file until it is primed, so a "nothing
    /// was read out of date" result cannot pass by accident.
    @Test("The model file system: the saved listing lacks the hidden file until it is primed")
    func savedListingLacksTheHiddenFileUntilPrimed() async throws {
        let parts = try await uploadMultipartEvent()
        defer { tearDown() }
        let fs = SavedListingFileSystem(cloud: cloud, savedListingLacks: hiddenPath(for: parts))

        let before = Set(try await fs.contentsOfDirectory(atPath: eventsDirectory).map(\.name))
        #expect(!before.contains(parts.last!))
        #expect(before.isSuperset(of: parts.dropLast()))
        #expect(fs.listingsFromOutOfDateListing == 1)

        try await fs.primeForActivity()
        let after = Set(try await fs.contentsOfDirectory(atPath: eventsDirectory).map(\.name))
        #expect(after.isSuperset(of: parts))
        #expect(fs.listingsFromOutOfDateListing == 1)
    }

    /// The double is as strict as CloudKit about an upload batch: one batch is one
    /// atomic operation with the default save policy.
    @Test("The model file system: a batch of files the cloud holds is accepted unwritten, and a mixed batch is refused whole")
    func modelFileSystemTreatsUploadBatchesAsCloudKitDoes() async throws {
        let parts = try await uploadMultipartEvent()
        defer { tearDown() }
        let fs = SavedListingFileSystem(cloud: cloud, savedListingLacks: [])
        let local = (rootDir as NSString).appendingPathComponent("upload.bin")
        try Data("new content".utf8).write(to: URL(fileURLWithPath: local))
        let held = eventsDirectory + "/" + parts[0]
        let new = eventsDirectory + "/new-file.cdeevent"
        let heldBefore = (rootDir as NSString).appendingPathComponent("held-before.bin")
        try await cloud.downloadFile(atPath: held, toLocalFile: heldBefore)

        try await fs.uploadLocalFiles(atPaths: [local], toPaths: [held])
        #expect(fs.uploadedPaths.isEmpty, "a file the cloud holds was written again")
        let heldAfter = (rootDir as NSString).appendingPathComponent("held-after.bin")
        try await cloud.downloadFile(atPath: held, toLocalFile: heldAfter)
        #expect(try Data(contentsOf: URL(fileURLWithPath: heldAfter)) == Data(contentsOf: URL(fileURLWithPath: heldBefore)))

        await #expect(throws: SavedListingFileSystem.BatchRefused.self) {
            try await fs.uploadLocalFiles(atPaths: [local, local], toPaths: [held, new])
        }
        #expect(!(try await cloud.fileExists(atPath: new).exists), "a refused batch wrote a file")

        try await fs.uploadLocalFiles(atPaths: [local], toPaths: [new])
        #expect(fs.uploadedPaths == [new])
    }
}
}

/// A model of a backend that keeps a listing of the cloud, as `CloudKitFileSystem`
/// does.
///
/// - `contentsOfDirectory` answers from the listing. Only `primeForActivity` brings
///   the listing up to date with the cloud (and not even that while `primingLags`).
/// - Existence checks, downloads and removals go to the cloud itself.
/// - One upload batch is one atomic operation with CloudKit's default save policy:
///   a batch of files the cloud already holds is accepted and writes nothing, a
///   batch of new files is written, and a batch that mixes the two is refused whole.
/// - A file this device uploads is added to the listing when the answer arrives.
private final class SavedListingFileSystem: CloudFileSystem, CloudFileSystemSetup, CloudFileSystemBatchOperations, @unchecked Sendable {

    /// A batch that mixes new files with files the cloud already holds.
    struct BatchRefused: Error {}

    let cloud: MemoryCloudFileSystem

    private let lock = NSLock()
    private var hidden: Set<String>
    private var callLog: [String] = []
    private var removed: [String] = []
    private var attempted: [String] = []
    private var written: [String] = []
    private var outOfDateListings = 0
    private var uploadBatchSize = 10
    private var failsAfter: Int?
    private var answersLostAfter: Int?
    private var uploadCount = 0
    private var primingDoesNotReport = false
    private var confirmed: [String] = []
    private var eventConfirmationsFailAfter: Int?
    private var eventConfirmationsAnswered = 0
    private var confirmationThrowsForMissing = false
    private var failingConfirmationPaths: Set<String> = []
    private var confirmationError: any Error = URLError(.notConnectedToInternet)
    private var uploadsOverwrite = false

    /// - Parameter hidden: Paths that are in the cloud but not in the saved listing.
    init(cloud: MemoryCloudFileSystem, savedListingLacks hidden: Set<String>) {
        self.cloud = cloud
        self.hidden = hidden
    }

    var calls: [String] { lock.withLock { callLog } }
    var removedPaths: [String] { lock.withLock { removed } }
    /// Every path an upload was asked to send, whatever became of it.
    var uploadAttempts: [String] { lock.withLock { attempted } }
    /// The paths an upload wrote to the cloud.
    var uploadedPaths: [String] { lock.withLock { written } }
    var pathsNotInListing: Set<String> { lock.withLock { hidden } }
    /// How many listings were answered while the listing lacked a file.
    var listingsFromOutOfDateListing: Int { lock.withLock { outOfDateListings } }

    /// Once this many files were uploaded, every later upload fails and writes
    /// nothing. The count starts when the value is set.
    var failUploadsAfter: Int? {
        get { lock.withLock { failsAfter } }
        set { lock.withLock { failsAfter = newValue; uploadCount = 0 } }
    }

    /// Once this many files were uploaded, every later upload still reaches the cloud
    /// but its answer is lost: the call throws and the listing does not get the files.
    /// The count starts when the value is set.
    var loseUploadAnswersAfter: Int? {
        get { lock.withLock { answersLostAfter } }
        set { lock.withLock { answersLostAfter = newValue; uploadCount = 0 } }
    }

    /// Every path `confirmFileExists` was asked about, answered or not.
    var confirmedPaths: [String] { lock.withLock { confirmed } }

    /// Once this many existence checks on event files were answered, every later one
    /// fails with a network error. The count starts when the value is set.
    var failEventConfirmationsAfter: Int? {
        get { lock.withLock { eventConfirmationsFailAfter } }
        set { lock.withLock { eventConfirmationsFailAfter = newValue; eventConfirmationsAnswered = 0 } }
    }

    /// The existence check for each of these paths fails with `error`.
    func failConfirmations(forPaths paths: Set<String>, with error: any Error = URLError(.notConnectedToInternet)) {
        lock.withLock {
            failingConfirmationPaths = paths
            confirmationError = error
        }
    }

    /// While set, the existence check throws for a file the cloud does not hold,
    /// where it should answer "not there". No built-in backend does this.
    var existenceCheckThrowsForAMissingFile: Bool {
        get { lock.withLock { confirmationThrowsForMissing } }
        set { lock.withLock { confirmationThrowsForMissing = newValue } }
    }

    /// While set, an upload writes every file, also over a file the cloud holds, as
    /// a folder or an object store does. Not set, it answers as one CloudKit batch.
    var uploadsWriteOverHeldFiles: Bool {
        get { lock.withLock { uploadsOverwrite } }
        set { lock.withLock { uploadsOverwrite = newValue } }
    }

    /// While set, priming does not add the files the listing lacks: the zone fetch
    /// does not report them yet.
    var primingLags: Bool {
        get { lock.withLock { primingDoesNotReport } }
        set { lock.withLock { primingDoesNotReport = newValue } }
    }

    private func enter(_ name: String) {
        lock.withLock { callLog.append(name) }
    }

    // MARK: CloudFileSystem

    var isConnected: Bool { true }

    func connect() async throws {
        try await cloud.connect()
    }

    func fetchUserIdentity() async throws -> sending (any NSObjectProtocol & NSCoding & NSCopying)? {
        try await cloud.fetchUserIdentity()
    }

    func fileExists(atPath path: String) async throws -> FileExistence {
        try await cloud.fileExists(atPath: path)
    }

    /// Asks the cloud, and corrects the listing with the answer.
    func confirmFileExists(atPath path: String) async throws -> FileExistence {
        enter("confirmFileExists")
        let failure = lock.withLock { () -> (any Error)? in
            failingConfirmationPaths.contains(path) ? confirmationError : nil
        }
        if let failure {
            lock.withLock { confirmed.append(path) }
            throw failure
        }
        let fails = lock.withLock { () -> Bool in
            confirmed.append(path)
            guard path.contains("/events/") else { return false }
            if let limit = eventConfirmationsFailAfter, eventConfirmationsAnswered >= limit { return true }
            eventConfirmationsAnswered += 1
            return false
        }
        if fails { throw URLError(.notConnectedToInternet) }
        let existence = try await cloud.fileExists(atPath: path)
        if existence.exists {
            lock.withLock { _ = hidden.remove(path) }
        } else if lock.withLock({ confirmationThrowsForMissing }) {
            throw CocoaError(.fileNoSuchFile)
        }
        return existence
    }

    func createDirectory(atPath path: String) async throws {
        try await cloud.createDirectory(atPath: path)
    }

    func contentsOfDirectory(atPath path: String) async throws -> [any CloudItem] {
        enter("contentsOfDirectory")
        let items = try await cloud.contentsOfDirectory(atPath: path)
        return lock.withLock {
            guard !hidden.isEmpty else { return items }
            outOfDateListings += 1
            return items.filter { !hidden.contains($0.path) }
        }
    }

    func removeItem(atPath path: String) async throws {
        enter("removeItem")
        lock.withLock {
            removed.append(path)
            hidden.remove(path)
        }
        try await cloud.removeItem(atPath: path)
    }

    func uploadLocalFile(atPath localPath: String, toPath remotePath: String) async throws {
        try await uploadLocalFiles(atPaths: [localPath], toPaths: [remotePath])
    }

    func downloadFile(atPath remotePath: String, toLocalFile localPath: String) async throws {
        try await cloud.downloadFile(atPath: remotePath, toLocalFile: localPath)
    }

    // MARK: CloudFileSystemSetup

    func performInitialPreparation() async throws {}

    func primeForActivity() async throws {
        enter("primeForActivity")
        lock.withLock {
            if !primingDoesNotReport { hidden.removeAll() }
        }
    }

    func directoryExists(atPath path: String) async throws -> Bool {
        let existence = try await fileExists(atPath: path)
        return existence.exists && existence.isDirectory
    }

    func repairEnsembleDirectory(atPath path: String) async throws {}

    func setLocalStoreDirectory(_ path: String?, discardingExistingCache: Bool) {}

    // MARK: CloudFileSystemBatchOperations

    var fileUploadMaximumBatchSize: Int {
        get { lock.withLock { uploadBatchSize } }
        set { lock.withLock { uploadBatchSize = newValue } }
    }

    /// One answer for the whole batch, as one CloudKit operation gives.
    func uploadLocalFiles(atPaths localPaths: [String], toPaths remotePaths: [String]) async throws {
        enter("uploadLocalFiles")
        let fails = lock.withLock { () -> Bool in
            attempted.append(contentsOf: remotePaths)
            if let limit = failsAfter, uploadCount >= limit { return true }
            return false
        }
        if fails { throw URLError(.notConnectedToInternet) }

        var held = 0
        for remote in remotePaths {
            if try await cloud.fileExists(atPath: remote).exists { held += 1 }
        }
        let overwrites = lock.withLock { uploadsOverwrite }
        if overwrites { held = 0 }
        if held > 0, held < remotePaths.count { throw BatchRefused() }
        if held == 0 {
            for (local, remote) in zip(localPaths, remotePaths) {
                try await cloud.uploadLocalFile(atPath: local, toPath: remote)
            }
        }

        let answerLost = lock.withLock { () -> Bool in
            if held == 0 { written.append(contentsOf: remotePaths) }
            if let limit = answersLostAfter, uploadCount >= limit {
                hidden.formUnion(remotePaths)
                return true
            }
            uploadCount += remotePaths.count
            hidden.subtract(remotePaths)
            return false
        }
        if answerLost { throw URLError(.timedOut) }
    }

    func downloadFiles(atPaths remotePaths: [String], toLocalFiles localPaths: [String]) async throws {
        for (remote, local) in zip(remotePaths, localPaths) {
            try await downloadFile(atPath: remote, toLocalFile: local)
        }
    }

    func removeItems(atPaths paths: [String]) async throws {
        for path in paths {
            try await removeItem(atPath: path)
        }
    }
}
