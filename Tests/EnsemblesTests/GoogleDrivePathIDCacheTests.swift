import Testing
import Foundation
@_spi(Testing) import EnsemblesGoogleDrive

/// The Google Drive file system keeps its folder and file ID caches in a
/// `GoogleDrivePathIDCache`. Calls into one file system can overlap (two ensembles
/// sharing it, an app's own call during a sync), and up to 3.2.1 two overlapping
/// listings crashed writing a plain dictionary (Massimo, 2026-12-20).
@Suite("GoogleDrivePathIDCacheTests")
struct GoogleDrivePathIDCacheTests {

    @Test("Values set are read back, removed, and removed under a prefix")
    func basicOperations() {
        let cache = GoogleDrivePathIDCache(["/": "root"])
        cache["/a"] = "1"
        cache["/a/b"] = "2"
        cache["/ab"] = "3"
        cache["/c"] = "4"
        #expect(cache["/a"] == "1")
        cache.removeValue(forKey: "/c")
        #expect(cache["/c"] == nil)
        cache.removeValues(withPrefix: "/a", keeping: "/")
        #expect(cache["/a"] == nil)
        #expect(cache["/a/b"] == nil)
        #expect(cache["/ab"] == nil, "a plain prefix match, as the dictionary filter it replaces")
        #expect(cache["/"] == "root")
    }

    @Test("Writes from many tasks at once do not corrupt the cache")
    func concurrentWrites() async {
        let cache = GoogleDrivePathIDCache([:])
        await withTaskGroup(of: Void.self) { group in
            for task in 0..<8 {
                group.addTask {
                    for i in 0..<5_000 {
                        cache["/t\(task)/\(i)"] = "\(i)"
                        _ = cache["/t\(task)/\(i / 2)"]
                        if i % 500 == 0 { cache.removeValues(withPrefix: "/t\(task)/1", keeping: nil) }
                    }
                }
            }
        }
        #expect(cache["/t0/4999"] == "4999")
        #expect(cache["/t7/4998"] == "4998")
    }
}
