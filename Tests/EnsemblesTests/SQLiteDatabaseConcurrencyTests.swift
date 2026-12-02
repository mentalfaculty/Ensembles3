import Testing
import Foundation
@_spi(Testing) import Ensembles

// One SQLiteDatabase connection is used from two threads at once: save captures
// run on the app's saving thread while ensemble operations (import, merge) run on
// the operation queue. Transactions are serialized by transactionLock, but plain
// statements outside a transaction were not. They share the statement cache and,
// for the same SQL, the same prepared statement, so one thread's bindings could
// be stepped by the other: a read returns another thread's row, or an insert
// writes another thread's values. The cache dictionary itself was also mutated
// from both threads.
@Suite("SQLiteDatabaseConcurrency", .serialized)
struct SQLiteDatabaseConcurrencyTests {

    private func removeFiles(of db: SQLiteDatabase) {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: db.path + suffix) }
    }

    private func makeTempDB() throws -> SQLiteDatabase {
        let path = NSTemporaryDirectory() + "/concurrency_\(ProcessInfo.processInfo.globallyUniqueString).db"
        let db = try SQLiteDatabase(path: path)
        try db.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, thread INTEGER, value INTEGER)")
        return db
    }

    @Test("Statements on one connection from many threads never mix up bindings or rows")
    func concurrentStatementsKeepTheirOwnBindings() throws {
        let db = try makeTempDB()
        defer { removeFiles(of: db) }
        let threads = 8
        let iterations = 400
        let lock = NSLock()
        nonisolated(unsafe) var mismatches: [String] = []
        nonisolated(unsafe) var errors: [String] = []

        DispatchQueue.concurrentPerform(iterations: threads) { thread in
            for i in 0..<iterations {
                let value = Int64(thread * 1_000_000 + i)
                do {
                    // The same SQL on every thread: one shared prepared statement.
                    try db.execute("INSERT INTO t (thread, value) VALUES (?, ?)", bindings: [.integer(Int64(thread)), .integer(value)])
                    let row = try db.querySingle("SELECT thread, value FROM t WHERE value = ?", bindings: [.integer(value)])
                    if row != [.integer(Int64(thread)), .integer(value)] {
                        lock.withLock { mismatches.append("thread \(thread) asked for \(value), got \(String(describing: row))") }
                    }
                    // New SQL each time: inserts into the statement cache from every thread.
                    let echoed = try db.queryScalar("SELECT ? + \(i % 50)", bindings: [.integer(value)])
                    if echoed != value + Int64(i % 50) {
                        lock.withLock { mismatches.append("thread \(thread) echo of \(value) gave \(String(describing: echoed))") }
                    }
                } catch {
                    lock.withLock { errors.append("thread \(thread): \(error)") }
                }
            }
        }

        #expect(errors.isEmpty, "\(errors.count) errors, first: \(errors.first ?? "")")
        #expect(mismatches.isEmpty, "\(mismatches.count) mixed-up results, first: \(mismatches.first ?? "")")
        let count = try db.queryScalar("SELECT COUNT(*) FROM t")
        #expect(count == Int64(threads * iterations))
        let wrongRows = try db.queryScalar("SELECT COUNT(*) FROM t WHERE value / 1000000 != thread")
        #expect(wrongRows == 0, "rows stored with another thread's values")
        db.close()
    }

    @Test("Closing while other threads run statements neither crashes nor deadlocks")
    func closeDuringConcurrentStatements() throws {
        for _ in 0..<20 {
            let db = try makeTempDB()
            defer { removeFiles(of: db) }
            DispatchQueue.concurrentPerform(iterations: 4) { worker in
                if worker == 0 {
                    usleep(200)
                    db.close()
                } else {
                    for i in 0..<200 {
                        _ = try? db.execute("INSERT INTO t (thread, value) VALUES (?, ?)", bindings: [.integer(Int64(worker)), .integer(Int64(i))])
                        _ = try? db.queryScalar("SELECT COUNT(*) FROM t")
                    }
                }
            }
            #expect(!db.isOpen)
        }
    }
}
