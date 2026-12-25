import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
@_spi(Testing) import EnsemblesGoogleDrive

/// Google Drive allows several folders with one name in one parent, and its listing can
/// miss a folder that another client made a moment ago. Massimo (2026-12-21, 3.2.2):
/// two devices that attach at the same moment on an empty Drive each made their own
/// folders, kept the IDs of their own copy, and from then on each synced alone with no
/// error. After a relaunch a device could pick the other copy and get
/// `storeUnregistered`. These tests run real ensembles against `FakeGoogleDrive`, which
/// models both Drive behaviours.
extension SyncTests {
@Suite("GoogleDriveSplit", .serialized)
@MainActor
struct GoogleDriveSplitTests {

    let drive: FakeGoogleDrive
    let stack: SyncTestStack

    init() {
        let drive = FakeGoogleDrive()
        self.drive = drive
        stack = SyncTestStack(rootDirectory: nil, cloudFileSystems: (
            drive.makeFileSystem(client: "device1"),
            drive.makeFileSystem(client: "device2")))
    }

    private func names(in context: NSManagedObjectContext) -> [String] {
        stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
    }

    /// How many folders have this path. More than one means the devices split.
    private func copies(of path: String) -> Int {
        drive.folderPaths().filter { $0 == path }.count
    }

    @Test("Two devices that attach at the same moment on an empty Drive end equal")
    func simultaneousAttachEndsEqual() async throws {
        stack.insertParent(name: "made-on-1", in: stack.context1)
        stack.save(stack.context1)
        stack.insertParent(name: "made-on-2", in: stack.context2)
        stack.save(stack.context2)

        // Neither device sees the other's new folders while both attach.
        drive.hidesNewItemsFromOtherClients = true
        async let attach1: Void = stack.ensemble1.attachPersistentStore()
        async let attach2: Void = stack.ensemble2.attachPersistentStore()
        _ = try await (attach1, attach2)
        drive.settle()

        // The race happened: without it this test would prove nothing.
        #expect(copies(of: "/com.ensembles.synctest") == 2, "each device made its own ensemble folder")

        try await stack.syncChanges()
        try await stack.syncChanges()

        #expect(names(in: stack.context1) == ["made-on-1", "made-on-2"])
        #expect(names(in: stack.context2) == ["made-on-1", "made-on-2"])

        // And it keeps working both ways.
        stack.insertParent(name: "later-on-2", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncChanges()
        #expect(names(in: stack.context1) == ["later-on-2", "made-on-1", "made-on-2"])
        #expect(names(in: stack.context2) == names(in: stack.context1))
    }

    @Test("After a relaunch on a split Drive the device stays attached and in sync")
    func relaunchOnSplitDriveStaysAttached() async throws {
        stack.insertParent(name: "made-on-1", in: stack.context1)
        stack.save(stack.context1)
        stack.insertParent(name: "made-on-2", in: stack.context2)
        stack.save(stack.context2)

        // Device 1 makes the older copy, device 2 the newer one (it cannot see the first).
        drive.hidesNewItemsFromOtherClients = true
        try await stack.ensemble1.attachPersistentStore()
        try await stack.ensemble2.attachPersistentStore()
        drive.settle()
        #expect(copies(of: "/com.ensembles.synctest") == 2, "each device made its own ensemble folder")

        try await stack.syncChanges()

        // A relaunch of device 1: a new file system that knows no IDs. Drive answers
        // newest first, so code that takes the first answer now picks device 2's copy,
        // where device 1 is not registered.
        let reopened = try #require(stack.reopenEnsemble1(cloudFileSystem: drive.makeFileSystem(client: "device1")))
        try await reopened.sync()
        #expect(reopened.isAttached)

        stack.insertParent(name: "after-relaunch-on-1", in: stack.context1)
        stack.save(stack.context1)
        try await stack.syncChanges()
        #expect(names(in: stack.context2) == ["after-relaunch-on-1", "made-on-1", "made-on-2"])
        #expect(names(in: stack.context1) == names(in: stack.context2))
    }

    @Test("Mixed fleet on a split Drive: no device loses its own data", arguments: [true, false])
    func mixedFleetOnSplitDrive(oldDeviceHasTheNewerCopy: Bool) async throws {
        // Device 1 runs this code; device 2 looks folders up as 3.2.2 did.
        let fs1 = drive.makeFileSystem(client: "device1")
        let fs2 = drive.makeFileSystem(client: "device2")
        fs2.resolvesFoldersAsUpTo322 = true
        let stack = SyncTestStack(rootDirectory: nil, cloudFileSystems: (fs1, fs2))
        func names(_ context: NSManagedObjectContext) -> [String] {
            stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
        }
        stack.insertParent(name: "made-on-new", in: stack.context1)
        stack.save(stack.context1)
        stack.insertParent(name: "made-on-old", in: stack.context2)
        stack.save(stack.context2)
        // Saves before the attach: the attach folds them into the device's baseline.
        for i in 1...8 {
            stack.insertParent(name: "old-before-attach-\(i)", in: stack.context2)
            stack.save(stack.context2)
        }

        drive.hidesNewItemsFromOtherClients = true
        if oldDeviceHasTheNewerCopy {
            try await stack.ensemble1.attachPersistentStore()
            try await stack.ensemble2.attachPersistentStore()
        } else {
            try await stack.ensemble2.attachPersistentStore()
            try await stack.ensemble1.attachPersistentStore()
        }
        drive.settle()
        #expect(drive.folderPaths().filter { $0 == "/com.ensembles.synctest" }.count == 2)

        var errors: [String] = []
        for round in 1...6 {
            if round == 2 || round == 5 {
                // A rebase on the new device folds history into a new baseline and
                // removes the files it replaces, in both copies.
                do { try await stack.ensemble1.sync(options: .forceRebase) } catch { errors.append("round \(round) rebase: \(error)") }
            }
            if round == 3 {
                stack.insertParent(name: "later-on-new", in: stack.context1)
                stack.save(stack.context1)
                stack.insertParent(name: "later-on-old", in: stack.context2)
                stack.save(stack.context2)
            }
            if round == 1 || round == 4 {
                for i in 1...5 {
                    stack.insertParent(name: "old-round\(round)-\(i)", in: stack.context2)
                    stack.save(stack.context2)
                    do { try await stack.ensemble2.sync() } catch { errors.append("round \(round) old save: \(error)") }
                }
            }
            for ensemble in [stack.ensemble1, stack.ensemble2] {
                do { try await ensemble.sync() } catch { errors.append("round \(round) \(ensemble === stack.ensemble1 ? "new" : "old"): \(error)") }
            }
        }
        // Idle syncs. When the 3.2.2 device writes to the newer copy, the new device's
        // rebase removes that device's baseline and the events it folded (they are in
        // the new baseline, which the 3.2.2 device cannot see). At every sync the 3.2.2
        // device uploads them all again and the new device downloads and removes them
        // again: its whole baseline plus each folded event, so the cost grows with its
        // history. Known and accepted for 3.2.3, Drew to confirm (2026-12-22): nothing
        // is lost, it ends when that device updates, and it needs a Drive that 3.2.2
        // already split. Pinned here: steady (not growing from sync to sync), only the
        // 3.2.2 device's own files, and none in the other order.
        var uploadsPerRound: [Int] = []
        var downloadsPerRound: [Int] = []
        var idleUploadNames: [String] = []
        for round in 1...3 {
            let ups = drive.uploadLog.count
            let downs = drive.downloadLog.count
            for ensemble in [stack.ensemble1, stack.ensemble2] {
                do { try await ensemble.sync() } catch { errors.append("idle \(round): \(error)") }
            }
            idleUploadNames += drive.uploadLog.dropFirst(ups)
            uploadsPerRound.append(drive.uploadLog.count - ups)
            downloadsPerRound.append(drive.downloadLog.count - downs)
        }
        let idleUploads = uploadsPerRound.reduce(0, +)
        if oldDeviceHasTheNewerCopy {
            #expect(idleUploadNames.allSatisfy { $0.hasSuffix(" by device2") }, "only the 3.2.2 device uploads")
            #expect(uploadsPerRound[1] == uploadsPerRound[2], "steady: \(uploadsPerRound)")
            #expect(downloadsPerRound[1] <= uploadsPerRound[1], "downloads: \(downloadsPerRound)")
            // Its baseline plus one event per save it made while attached (5 + 5 + 1).
            #expect(uploadsPerRound[2] <= 1 + 10 + 1)
        } else {
            #expect(idleUploads == 0)
            #expect(downloadsPerRound.reduce(0, +) == 0)
        }
        let cloudFiles = drive.fileNames()
        print("RESULT mixedFleet oldHasNewer=\(oldDeviceHasTheNewerCopy) new=\(names(stack.context1)) old=\(names(stack.context2)) newAttached=\(stack.ensemble1.isAttached) oldAttached=\(stack.ensemble2.isAttached) errors=\(errors) files=\(cloudFiles.count) idleUploadsPerRound=\(uploadsPerRound) idleDownloadsPerRound=\(downloadsPerRound)")

        // Nothing either device made is lost on it, and the new device sees both.
        let madeOnOld = ["made-on-old", "later-on-old"] + (1...8).map { "old-before-attach-\($0)" }
            + [1, 4].flatMap { r in (1...5).map { "old-round\(r)-\($0)" } }
        #expect(Set(madeOnOld).isSubset(of: names(stack.context2)))
        #expect(Set(madeOnOld + ["made-on-new", "later-on-new"]).isSubset(of: names(stack.context1)))
        if oldDeviceHasTheNewerCopy {
            // While the split lasts, the 3.2.2 device gets nothing from the new device,
            // as in a fleet that is all 3.2.2. Pinned so a change shows.
            #expect(!names(stack.context2).contains("made-on-new"))
        } else {
            #expect(names(stack.context2) == names(stack.context1))
        }
    }

    @Test("Mixed fleet on a normal Drive: a 3.2.2 device and a new one end equal")
    func mixedFleetOnNormalDrive() async throws {
        let fs2 = drive.makeFileSystem(client: "device2")
        fs2.resolvesFoldersAsUpTo322 = true
        let stack = SyncTestStack(rootDirectory: nil, cloudFileSystems: (drive.makeFileSystem(client: "device1"), fs2))
        func names(_ context: NSManagedObjectContext) -> [String] {
            stack.fetchParents(in: context).compactMap { $0.value(forKey: "name") as? String }.sorted()
        }
        stack.insertParent(name: "made-on-new", in: stack.context1)
        stack.save(stack.context1)
        stack.insertParent(name: "made-on-old", in: stack.context2)
        stack.save(stack.context2)
        try await stack.attachStores()
        try await stack.syncChanges()
        try await stack.ensemble1.sync(options: .forceRebase)
        stack.insertParent(name: "later-on-old", in: stack.context2)
        stack.save(stack.context2)
        try await stack.syncChanges()

        #expect(drive.folderPaths().filter { $0 == "/com.ensembles.synctest" }.count == 1)
        #expect(names(stack.context1) == ["later-on-old", "made-on-new", "made-on-old"])
        #expect(names(stack.context2) == names(stack.context1))
    }

    @Test("Two devices that attach one after the other make one set of folders")
    func ordinaryAttachMakesNoCopies() async throws {
        // Control: the fix must not change the normal case.
        stack.insertParent(name: "made-on-1", in: stack.context1)
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChanges()

        #expect(copies(of: "/com.ensembles.synctest") == 1)
        #expect(copies(of: "/com.ensembles.synctest/events") == 1)
        #expect(names(in: stack.context2) == ["made-on-1"])
    }

    @Test("The device that removed the ensemble can attach again in the same launch")
    func attachAgainAfterRemovingTheEnsemble() async throws {
        // Massimo's third report (2026-12-20): the deleting device kept the IDs of the
        // removed folders, and every attach in that launch failed with 404.
        let fs1 = drive.makeFileSystem(client: "device1")
        let stack = SyncTestStack(rootDirectory: nil, cloudFileSystems: (fs1, drive.makeFileSystem(client: "device2")))
        stack.insertParent(name: "made-on-1", in: stack.context1)
        stack.save(stack.context1)
        try await stack.attachStores()
        try await stack.syncChanges()

        try await stack.ensemble1.detachPersistentStore()
        try await CoreDataEnsemble.removeEnsemble(withIdentifier: "com.ensembles.synctest", in: fs1)

        // Device 2 finds itself unregistered and is detached; it attaches again and so
        // makes the ensemble again.
        await #expect(throws: EnsembleError.storeUnregistered) { try await stack.ensemble2.sync() }
        try await stack.ensemble2.attachPersistentStore()

        // Device 1, same launch, same file system.
        try await stack.ensemble1.attachPersistentStore()
        try await stack.syncChanges()
        #expect(stack.fetchParents(in: stack.context2).count == 1)
    }
}
}

/// The file system alone, on a Drive where one path has two folders.
@Suite("GoogleDriveFolderCopies")
struct GoogleDriveFolderCopiesTests {

    /// Makes `/ens/events` twice: client a's copy first (older), then client b's.
    /// Client b's file system still holds the IDs of its own copy.
    private func splitDrive() async throws -> FakeGoogleDrive {
        try await splitDriveAndClients().drive
    }

    private func splitDriveAndClients() async throws -> (drive: FakeGoogleDrive, a: GoogleDriveCloudFileSystem, b: GoogleDriveCloudFileSystem) {
        let drive = FakeGoogleDrive()
        let a = drive.makeFileSystem(client: "a")
        let b = drive.makeFileSystem(client: "b")
        drive.hidesNewItemsFromOtherClients = true
        try await a.createDirectory(atPath: "/ens")
        try await a.createDirectory(atPath: "/ens/events")
        try await b.createDirectory(atPath: "/ens")
        try await b.createDirectory(atPath: "/ens/events")
        drive.settle()
        #expect(drive.folderPaths().filter { $0 == "/ens/events" }.count == 2)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("x".utf8).write(to: file)
        try await a.uploadLocalFile(atPath: file.path, toPath: "/ens/events/from-a")
        try await b.uploadLocalFile(atPath: file.path, toPath: "/ens/events/from-b")
        #expect(drive.parentOfItem(named: "from-b") != drive.oldestFolder(atPath: "/ens/events"), "b wrote to its own copy")
        return (drive, a, b)
    }

    private func upload(_ name: String, to folder: String, with fs: GoogleDriveCloudFileSystem) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(name.utf8).write(to: file)
        try await fs.uploadLocalFile(atPath: file.path, toPath: folder + "/" + name)
    }

    private func prime(_ fs: GoogleDriveCloudFileSystem) async throws {
        // As the ensemble does at the start of every attach and sync.
        try await ((fs as any CloudFileSystem) as? CloudFileSystemSetup)?.primeForActivity()
    }

    @Test("A listing shows the items of every copy of the folder")
    func listingReadsEveryCopy() async throws {
        let drive = try await splitDrive()
        let c = drive.makeFileSystem(client: "c")
        let names = try await c.contentsOfDirectory(atPath: "/ens/events").map(\.name).sorted()
        #expect(names == ["from-a", "from-b"])
        #expect(try await c.fileExists(atPath: "/ens/events/from-b").exists)
    }

    @Test("A listing of the parent keeps every copy of a subfolder")
    func parentListingKeepsEveryCopy() async throws {
        let drive = try await splitDrive()
        let c = drive.makeFileSystem(client: "c")
        // The parent listing finds both copies of "events"; the next listing must use both.
        #expect(try await c.contentsOfDirectory(atPath: "/ens").map(\.name) == ["events"])
        let names = try await c.contentsOfDirectory(atPath: "/ens/events").map(\.name).sorted()
        #expect(names == ["from-a", "from-b"])
    }

    @Test("After the next prime, every client writes to the oldest copy")
    func writesGoToTheOldestCopy() async throws {
        // Client b holds the IDs of its own, newer copy until it primes.
        let (drive, _, b) = try await splitDriveAndClients()
        try await prime(b)
        try await upload("new-from-b", to: "/ens/events", with: b)

        // Client a's copy is the older one.
        #expect(drive.parentOfItem(named: "new-from-b") != nil)
        #expect(drive.parentOfItem(named: "new-from-b") == drive.oldestFolder(atPath: "/ens/events"))
    }

    @Test("Removing a path removes it from every copy")
    func removeTakesEveryCopy() async throws {
        let drive = try await splitDrive()
        let c = drive.makeFileSystem(client: "c")
        try await c.removeItem(atPath: "/ens/events")
        #expect(drive.folderPaths().filter { $0.hasPrefix("/ens/events") }.isEmpty)
        #expect(drive.folderPaths().filter { $0 == "/ens" }.count == 2, "the parent copies stay")
    }

    @Test("A race in a subfolder only is read from both copies")
    func subfolderOnlyRace() async throws {
        let drive = FakeGoogleDrive()
        let a = drive.makeFileSystem(client: "a")
        let b = drive.makeFileSystem(client: "b")
        try await a.createDirectory(atPath: "/ens")
        drive.hidesNewItemsFromOtherClients = true
        try await a.createDirectory(atPath: "/ens/events")
        try await b.createDirectory(atPath: "/ens/events")
        try await upload("from-a", to: "/ens/events", with: a)
        try await upload("from-b", to: "/ens/events", with: b)
        drive.settle()
        #expect(drive.folderPaths().filter { $0 == "/ens" }.count == 1)
        #expect(drive.folderPaths().filter { $0 == "/ens/events" }.count == 2)

        try await prime(a)
        #expect(try await a.contentsOfDirectory(atPath: "/ens/events").map(\.name).sorted() == ["from-a", "from-b"])
    }

    @Test("Removing a folder forgets its IDs without a prime")
    func removeForgetsIDs() async throws {
        // Massimo (2026-12-20): the device that removed the ensemble kept the removed
        // folders' IDs, and every later call in that launch failed with 404.
        let drive = FakeGoogleDrive()
        let a = drive.makeFileSystem(client: "a")
        let b = drive.makeFileSystem(client: "b")
        try await a.createDirectory(atPath: "/ens")
        try await a.createDirectory(atPath: "/ens/events")
        try await upload("old", to: "/ens/events", with: a)
        _ = try await a.contentsOfDirectory(atPath: "/ens/events")
        try await a.removeItem(atPath: "/ens")
        try await b.createDirectory(atPath: "/ens")
        try await b.createDirectory(atPath: "/ens/events")

        // No prime on a: its own removal must have cleared what it knew.
        #expect(try await a.fileExists(atPath: "/ens/events").isDirectory)
        try await upload("new", to: "/ens/events", with: a)
        #expect(try await b.contentsOfDirectory(atPath: "/ens/events").map(\.name) == ["new"])
    }

    @Test("Copies made in the same millisecond: every client picks the same one")
    func equalCreationTimes() async throws {
        let drive = FakeGoogleDrive()
        drive.givesEveryItemOneCreationTime = true
        drive.hidesNewItemsFromOtherClients = true
        try await drive.makeFileSystem(client: "a").createDirectory(atPath: "/ens")
        try await drive.makeFileSystem(client: "b").createDirectory(atPath: "/ens")
        drive.settle()
        #expect(drive.folderPaths().filter { $0 == "/ens" }.count == 2)

        // The fake answers equal times in a new order each time, so eight clients that
        // took the first answer would almost surely not all agree.
        for i in 1...8 {
            try await upload("from-\(i)", to: "/ens", with: drive.makeFileSystem(client: "c\(i)"))
        }
        let parents = Set((1...8).map { drive.parentOfItem(named: "from-\($0)") })
        #expect(parents.count == 1 && parents.first! != nil)
    }

    @Test("Listings and folder look-ups read every page")
    func readsEveryPage() async throws {
        let drive = FakeGoogleDrive()
        drive.maximumPageSize = 2
        drive.hidesNewItemsFromOtherClients = true
        for client in ["a", "b", "c"] {
            try await drive.makeFileSystem(client: client).createDirectory(atPath: "/ens")
        }
        drive.settle()
        let a = drive.makeFileSystem(client: "a")
        for i in 1...5 {
            try await upload("file\(i)", to: "/ens", with: a)
        }
        try await upload("from-b", to: "/ens", with: drive.makeFileSystem(client: "b"))

        // Three copies of /ens need two pages to find; seven files need four.
        let names = try await drive.makeFileSystem(client: "d").contentsOfDirectory(atPath: "/ens").map(\.name).sorted()
        #expect(names == ["file1", "file2", "file3", "file4", "file5", "from-b"])
        #expect(drive.parentOfItem(named: "from-b") == drive.parentOfItem(named: "file1"), "both write to the oldest copy")
    }

    @Test("A stale folder ID does not make a file look absent")
    func staleIDDoesNotMeanAbsent() async throws {
        let drive = FakeGoogleDrive()
        let a = drive.makeFileSystem(client: "a")
        let b = drive.makeFileSystem(client: "b")
        drive.hidesNewItemsFromOtherClients = true
        try await a.createDirectory(atPath: "/ens")
        try await b.createDirectory(atPath: "/ens")
        drive.settle()
        #expect(drive.folderPaths().filter { $0 == "/ens" }.count == 2)
        try await upload("store1", to: "/ens", with: a)

        // c resolves both copies of /ens; then b's copy is removed by its ID.
        let c = drive.makeFileSystem(client: "c")
        #expect(try await c.fileExists(atPath: "/ens/other").exists == false)
        drive.removeFolder(atPath: "/ens", newest: true)
        #expect(drive.folderPaths() == ["/ens"], "the copy that holds the file stays")

        // The cached set now holds a dead ID; a query naming it answers 404.
        #expect(try await c.fileExists(atPath: "/ens/store1").exists)
        #expect(try await c.confirmFileExists(atPath: "/ens/store1").exists)
    }
}
