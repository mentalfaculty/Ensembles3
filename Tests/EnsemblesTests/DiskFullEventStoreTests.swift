import Testing
import Foundation
import CoreData
import SQLite3
@_spi(Testing) import Ensembles
import EnsemblesLocalFile

/// A small HFS+ disk image, mounted for one test, that the test can fill to the last
/// byte and free again: a real "database or disk is full" (SQLITE_FULL), not a fake.
final class SmallDiskImage {
    let mountPoint: String
    private let folder: String
    private let imagePath: String
    private var fillerPath: String { (mountPoint as NSString).appendingPathComponent("filler") }

    init(megabytes: Int = 40) throws {
        folder = (NSTemporaryDirectory() as NSString).appendingPathComponent("E3DiskFull_\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        imagePath = (folder as NSString).appendingPathComponent("disk.dmg")
        mountPoint = (folder as NSString).appendingPathComponent("mnt")
        do {
            try Self.hdiutil(["create", "-size", "\(megabytes)m", "-fs", "HFS+", "-layout", "NONE", "-volname", "E3DiskFull", imagePath])
            try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            try Self.hdiutil(["attach", imagePath, "-nobrowse", "-noverify", "-mountpoint", mountPoint])
        } catch {
            // No deinit runs for a throwing init: remove what was made.
            try? FileManager.default.removeItem(atPath: folder)
            throw error
        }
    }

    /// Whether this machine can make and mount a disk image (not in every CI sandbox). The
    /// tests that need one are skipped where it cannot.
    static let canMount: Bool = {
        guard let image = try? SmallDiskImage(megabytes: 2) else { return false }
        image.detach()
        return true
    }()

    /// Writes zeros until the volume refuses another byte. Returns the bytes written.
    @discardableResult
    func fill() throws -> Int {
        FileManager.default.createFile(atPath: fillerPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: fillerPath))
        defer { try? handle.close() }
        var written = 0
        for chunk in [1 << 20, 64 << 10, 4 << 10, 512, 1] {
            let data = Data(count: chunk)
            while (try? handle.write(contentsOf: data)) != nil { written += chunk }
        }
        return written
    }

    /// Gives back `bytes` of the filler, so a new file can be made but not grown much.
    func leave(_ bytes: Int) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: fillerPath))
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.truncate(atOffset: size > UInt64(bytes) ? size - UInt64(bytes) : 0)
    }

    func free() {
        try? FileManager.default.removeItem(atPath: fillerPath)
    }

    func detach() {
        try? Self.hdiutil(["detach", mountPoint, "-force"])
        try? FileManager.default.removeItem(atPath: folder)
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw NSError(domain: "SmallDiskImage", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "hdiutil \(arguments.first ?? "") failed"])
        }
    }
}

extension SyncTests {
@Suite("DiskFullEventStore", .serialized, .enabled(if: SmallDiskImage.canMount, "hdiutil cannot mount a disk image here"))
@MainActor
struct DiskFullEventStoreTests {

    private func eventDatabasePath(_ stack: SyncTestStack) -> String {
        let root = EventStore.pathToEventDataRootDirectory(forRootDirectory: stack.eventDataRoot1, ensembleIdentifier: "com.ensembles.synctest")
        let found = FileManager.default.enumerator(atPath: root)?.compactMap { $0 as? String }.first { ($0 as NSString).lastPathComponent == "eventstore.db" }
        return found.map { (root as NSString).appendingPathComponent($0) } ?? (root as NSString).appendingPathComponent("eventstore.db")
    }

    private func value(of name: String, in context: NSManagedObjectContext, stack: SyncTestStack) -> Double? {
        nonisolated(unsafe) var result: Double?
        context.performAndWait {
            result = (stack.fetchParent(named: name, in: context)?.value(forKey: "doubleProperty") as? NSNumber)?.doubleValue
        }
        return result
    }

    // Device 1 saves an edit, a delete and an insert, then its app is relaunched while the
    // disk is full. Today the ensemble's initializer takes the "corrupt store" path: it
    // deletes the event data (with the edit and the delete that were never exported) and
    // makes an empty, unattached store. A host that attaches again (Studies: when the person
    // turns sync back on) imports the store with the cloud winning, so the edit is undone
    // and the deleted object comes back.
    @Test("A launch with a full disk keeps the event store and the changes not yet synced")
    func fullDiskLaunchKeepsUnsyncedChanges() async throws {
        let disk = try SmallDiskImage()
        defer { disk.detach() }
        var stack: SyncTestStack! = SyncTestStack(rootDirectory: (disk.mountPoint as NSString).appendingPathComponent("sync"))
        defer { stack = nil }

        try await stack.attachStores()
        stack.insertParent(name: "edited", in: stack.context1).setValue(1.0, forKey: "doubleProperty")
        stack.insertParent(name: "deleted", in: stack.context1)
        stack.save(stack.context1)
        try await stack.syncChanges()
        #expect(value(of: "edited", in: stack.context2, stack: stack) == 1.0)
        #expect(stack.fetchParent(named: "deleted", in: stack.context2) != nil)

        // Changes on device 1 that are saved but not yet synced.
        stack.context1.performAndWait {
            stack.fetchParent(named: "edited", in: stack.context1)?.setValue(2.0, forKey: "doubleProperty")
            if let doomed = stack.fetchParent(named: "deleted", in: stack.context1) { stack.context1.delete(doomed) }
        }
        stack.insertParent(name: "inserted", in: stack.context1)
        stack.save(stack.context1)

        // Relaunch on a full disk.
        let databasePath = eventDatabasePath(stack)
        #expect(FileManager.default.fileExists(atPath: databasePath))
        let filled = try disk.fill()
        #expect(filled > 0)
        // The disk really is full for the event store: opening it (the same call the
        // initializer makes) fails with a disk-full error. Without this the test could
        // pass on a file system that still had room.
        stack.ensemble1.dismantle()
        do {
            _ = try EventStore(opening: "com.ensembles.synctest", pathToEventDataRootDirectory: stack.eventDataRoot1)
            Issue.record("the event store opened on the full disk, so this test proves nothing")
        } catch {
            #expect(SQLiteError.isDiskFullError(error), "opening on the full disk threw \(error), not a disk-full error")
        }
        let reopened = stack.reopenEnsemble1()
        #expect(reopened == nil, "the full disk launch made an ensemble")
        #expect(FileManager.default.fileExists(atPath: databasePath), "the full disk launch deleted the event database")

        // Space comes back; the next launch, and a sync.
        disk.free()
        let later = try #require(stack.reopenEnsemble1())
        #expect(later.isAttached, "the next launch with space is not attached")
        if !later.isAttached {
            // What a host does to sync again (Studies: the person turns sync back on).
            try await stack.attachEnsemble(later)
        }
        try await stack.syncChanges()

        let edited1 = value(of: "edited", in: stack.context1, stack: stack)
        let edited2 = value(of: "edited", in: stack.context2, stack: stack)
        let deletedBack1 = stack.fetchParent(named: "deleted", in: stack.context1) != nil
        let deletedBack2 = stack.fetchParent(named: "deleted", in: stack.context2) != nil
        let inserted2 = stack.fetchParent(named: "inserted", in: stack.context2) != nil
        #expect(edited1 == 2.0, "device 1 lost its own edit")
        #expect(edited2 == 2.0, "device 1's edit never reached device 2")
        #expect(!deletedBack1, "the object device 1 deleted came back on device 1")
        #expect(!deletedBack2, "device 1's delete never reached device 2")
        #expect(inserted2)
    }

    // The store's metadata names a persistent store identifier but the event database is
    // gone (an Ensembles 2 upgrade, or stale metadata), and the disk has room for a new file
    // but not for the database's setup. The failed open must not leave the empty database
    // file SQLite made: the next launch would take it for a real store and skip the
    // stale-metadata clean-up, reading as attached with no events. (On a disk with no room
    // at all SQLite cannot make the file: SQLITE_CANTOPEN, and nothing is left.)
    @Test("A full disk with metadata but no event database leaves no empty database behind")
    func fullDiskWithoutDatabaseLeavesNoEmptyDatabase() async throws {
        let disk = try SmallDiskImage()
        defer { disk.detach() }
        var stack: SyncTestStack! = SyncTestStack(rootDirectory: (disk.mountPoint as NSString).appendingPathComponent("sync"))
        defer { stack = nil }

        try await stack.attachStores()
        stack.ensemble1.dismantle()
        let databasePath = eventDatabasePath(stack)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: databasePath + suffix) }
        #expect(!FileManager.default.fileExists(atPath: databasePath))

        let filled = try disk.fill()
        #expect(filled > 0)
        try disk.leave(8 << 10)
        do {
            _ = try EventStore(opening: "com.ensembles.synctest", pathToEventDataRootDirectory: stack.eventDataRoot1)
            Issue.record("the event store opened on the nearly full disk, so this test proves nothing")
        } catch {
            #expect(SQLiteError.isDiskFullError(error), "opening on the nearly full disk threw \(error), not a disk-full error")
        }
        #expect(!FileManager.default.fileExists(atPath: databasePath), "the failed open left an empty event database")
        #expect(stack.reopenEnsemble1() == nil, "the nearly full disk launch made an ensemble")
        #expect(!FileManager.default.fileExists(atPath: databasePath), "the failed open left an empty event database")

        // Space comes back: the stale metadata is discarded as before, so the store reads as
        // not attached and the host attaches normally.
        disk.free()
        let later = try #require(stack.reopenEnsemble1())
        #expect(!later.isAttached, "a store with no events reads as attached")
    }
}
}

@Suite("SQLiteError.isDiskFullError")
struct DiskFullErrorTests {
    @Test("SQLite's full codes, and out-of-space file errors, count as disk full")
    func diskFullErrors() {
        #expect(SQLiteError.isDiskFullError(SQLiteError.executionFailed(code: SQLITE_FULL, message: "", sql: "COMMIT")))
        #expect(SQLiteError.isDiskFullError(SQLiteError.openFailed(code: SQLITE_FULL | (1 << 8), message: "")))
        #expect(SQLiteError.isDiskFullError(CocoaError(.fileWriteOutOfSpace)))
        #expect(SQLiteError.isDiskFullError(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        #expect(SQLiteError.isDiskFullError(wrapped))
    }

    @Test("Other failures do not count as disk full")
    func otherErrors() {
        #expect(!SQLiteError.isDiskFullError(SQLiteError.executionFailed(code: SQLITE_CORRUPT, message: "", sql: "")))
        #expect(!SQLiteError.isDiskFullError(SQLiteError.openFailed(code: SQLITE_BUSY, message: "")))
        #expect(!SQLiteError.isDiskFullError(SQLiteError.databaseClosed))
        #expect(!SQLiteError.isDiskFullError(CocoaError(.fileWriteNoPermission)))
        #expect(!SQLiteError.isDiskFullError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
    }
}
