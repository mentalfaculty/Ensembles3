#if Zip
import Testing
import Foundation
@_spi(Testing) import Ensembles
import EnsemblesMemory
@_spi(Testing) import EnsemblesZip

@Suite("ZipCloudFileSystem")
struct ZipCloudFileSystemTests {

    let memoryFS = MemoryCloudFileSystem()
    let tempDir: String

    init() throws {
        tempDir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("ZipCloudFileSystemTests/\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
    }

    private func tempFile(_ name: String = "test.dat") -> String {
        (tempDir as NSString).appendingPathComponent(name)
    }

    private func writeLocalFile(_ content: String, name: String = "test.dat") throws -> String {
        let path = tempFile(name)
        try Data(content.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    // MARK: - Temporary Folder

    /// The app or the system can empty the temporary directory while the file system lives.
    @Test("Transfers work after the temporary folder was removed", arguments: [false, true])
    func temporaryFolderRemoved(batch: Bool) async throws {
        let fileSystem = ZipCloudFileSystem(cloudFileSystem: memoryFS)
        let first = try writeLocalFile("first", name: "first")
        let second = try writeLocalFile("second", name: "second")
        let remote = ["data/first", "data/second"]
        let results = [tempFile("result1"), tempFile("result2")]

        try FileManager.default.removeItem(atPath: fileSystem.tempDirPath)
        if batch {
            try await fileSystem.uploadLocalFiles(atPaths: [first, second], toPaths: remote)
        } else {
            try await fileSystem.uploadLocalFile(atPath: first, toPath: remote[0])
            try await fileSystem.uploadLocalFile(atPath: second, toPath: remote[1])
        }

        try FileManager.default.removeItem(atPath: fileSystem.tempDirPath)
        if batch {
            try await fileSystem.downloadFiles(atPaths: remote, toLocalFiles: results)
        } else {
            try await fileSystem.downloadFile(atPath: remote[0], toLocalFile: results[0])
            try await fileSystem.downloadFile(atPath: remote[1], toLocalFile: results[1])
        }

        #expect(try results.map { try String(contentsOfFile: $0, encoding: .utf8) } == ["first", "second"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fileSystem.tempDirPath).isEmpty)
    }

    // MARK: - Round-trip

    @Test("Upload and download round-trips file content")
    func roundTrip() async throws {
        let zipFS = ZipCloudFileSystem(cloudFileSystem: memoryFS)
        let content = "Hello, Ensembles Zip!"
        let localPath = try writeLocalFile(content)

        try await zipFS.uploadLocalFile(atPath: localPath, toPath: "data/file.json")

        // The inner FS should have the file with .cdezip extension
        let innerExistence = try await memoryFS.fileExists(atPath: "data/file.json.cdezip")
        #expect(innerExistence.exists)

        // The plain path should not exist
        let plainExistence = try await memoryFS.fileExists(atPath: "data/file.json")
        #expect(!plainExistence.exists)

        // Download through the zip FS
        let downloadPath = tempFile("downloaded.json")
        try await zipFS.downloadFile(atPath: "data/file.json", toLocalFile: downloadPath)

        let downloaded = try String(contentsOfFile: downloadPath, encoding: .utf8)
        #expect(downloaded == content)
    }

    @Test("fileExists finds .cdezip files")
    func fileExistsFindsZipped() async throws {
        let zipFS = ZipCloudFileSystem(cloudFileSystem: memoryFS)
        let localPath = try writeLocalFile("data")

        try await zipFS.uploadLocalFile(atPath: localPath, toPath: "file.bin")

        let existence = try await zipFS.fileExists(atPath: "file.bin")
        #expect(existence.exists)
    }

    // MARK: - Confirmed existence

    /// The clean-up of a device's own unfinished upload trusts this answer before it
    /// deletes files, so it must come from the wrapped backend's confirmed check, and
    /// for the path the wrapper stores.
    @Test("confirmFileExists asks the wrapped backend's confirmed check: the .cdezip path first, then the plain path")
    func confirmFileExistsAsksZippedThenPlain() async throws {
        let spy = ExistenceSpyFileSystem()
        let zipFS = ZipCloudFileSystem(cloudFileSystem: spy)

        // Stored zipped: one question, about the zipped path.
        await spy.inner.createFile(atPath: "/e/events/a.cdeevent.cdezip", data: Data())
        #expect(try await zipFS.confirmFileExists(atPath: "/e/events/a.cdeevent").exists)
        #expect(spy.confirmFileExistsPaths == ["/e/events/a.cdeevent.cdezip"])

        // Stored plain (the delegate refused compression, or a device with no zip layer wrote it).
        spy.confirmFileExistsPaths = []
        await spy.inner.createFile(atPath: "/e/events/b.cdeevent", data: Data())
        #expect(try await zipFS.confirmFileExists(atPath: "/e/events/b.cdeevent").exists)
        #expect(spy.confirmFileExistsPaths == ["/e/events/b.cdeevent.cdezip", "/e/events/b.cdeevent"])

        // Not stored: both are asked, and the answer is "not there".
        spy.confirmFileExistsPaths = []
        #expect(!(try await zipFS.confirmFileExists(atPath: "/e/events/c.cdeevent").exists))
        #expect(spy.confirmFileExistsPaths == ["/e/events/c.cdeevent.cdezip", "/e/events/c.cdeevent"])

        // Never the ordinary check, which a backend may answer from a cache.
        #expect(spy.fileExistsPaths.isEmpty)
    }

    /// "Not there" lets the clean-up delete files. A check that could not be made must
    /// stay an error, for either of the two paths.
    @Test("confirmFileExists throws when the wrapped backend could not be asked, and never answers \"not there\" for it")
    func confirmFileExistsPassesOnAFailure() async throws {
        let spy = ExistenceSpyFileSystem()
        let zipFS = ZipCloudFileSystem(cloudFileSystem: spy)
        await spy.inner.createFile(atPath: "/e/events/a.cdeevent.cdezip", data: Data())
        await spy.inner.createFile(atPath: "/e/events/b.cdeevent", data: Data())

        spy.unansweredConfirmationPaths = ["/e/events/a.cdeevent.cdezip"]
        await #expect(throws: URLError.self) { _ = try await zipFS.confirmFileExists(atPath: "/e/events/a.cdeevent") }
        #expect(spy.confirmFileExistsPaths == ["/e/events/a.cdeevent.cdezip"], "a failed check of the zipped path must not fall through to the plain path")

        spy.confirmFileExistsPaths = []
        spy.unansweredConfirmationPaths = ["/e/events/b.cdeevent"]
        await #expect(throws: URLError.self) { _ = try await zipFS.confirmFileExists(atPath: "/e/events/b.cdeevent") }
        #expect(spy.confirmFileExistsPaths == ["/e/events/b.cdeevent.cdezip", "/e/events/b.cdeevent"])
    }

    @Test("contentsOfDirectory strips .cdezip extension")
    func contentsStripsExtension() async throws {
        let zipFS = ZipCloudFileSystem(cloudFileSystem: memoryFS)

        await memoryFS.createFile(atPath: "dir/a.json.cdezip", data: Data("zip".utf8))
        await memoryFS.createFile(atPath: "dir/b.txt", data: Data("plain".utf8))

        let contents = try await zipFS.contentsOfDirectory(atPath: "dir")
        let names = contents.map(\.name).sorted()

        #expect(names == ["a.json", "b.txt"])
    }

    @Test("removeItem removes both .cdezip and plain paths")
    func removeItemBoth() async throws {
        let zipFS = ZipCloudFileSystem(cloudFileSystem: memoryFS)

        await memoryFS.createFile(atPath: "file.dat.cdezip", data: Data())
        await memoryFS.createFile(atPath: "file.dat", data: Data())

        try await zipFS.removeItem(atPath: "file.dat")

        let zipped = try await memoryFS.fileExists(atPath: "file.dat.cdezip")
        let plain = try await memoryFS.fileExists(atPath: "file.dat")
        #expect(!zipped.exists)
        #expect(!plain.exists)
    }

    @Test("Download falls back to uncompressed file")
    func downloadFallbackToPlain() async throws {
        let zipFS = ZipCloudFileSystem(cloudFileSystem: memoryFS)
        let content = "plain content"

        // Put a plain file in the inner FS (no .cdezip)
        let localPath = try writeLocalFile(content, name: "source.dat")
        try await memoryFS.uploadLocalFile(atPath: localPath, toPath: "plain/file.dat")

        let downloadPath = tempFile("fallback.dat")
        try await zipFS.downloadFile(atPath: "plain/file.dat", toLocalFile: downloadPath)

        let downloaded = try String(contentsOfFile: downloadPath, encoding: .utf8)
        #expect(downloaded == content)
    }

    @Test("Delegate can prevent compression")
    func delegatePreventsCompression() async throws {
        let zipFS = ZipCloudFileSystem(cloudFileSystem: memoryFS)
        let noCompressDelegate = NoCompressDelegate()
        zipFS.delegate = noCompressDelegate

        let localPath = try writeLocalFile("no compress")
        try await zipFS.uploadLocalFile(atPath: localPath, toPath: "file.dat")

        // Should be stored without .cdezip
        let plainExists = try await memoryFS.fileExists(atPath: "file.dat")
        let zippedExists = try await memoryFS.fileExists(atPath: "file.dat.cdezip")
        #expect(plainExists.exists)
        #expect(!zippedExists.exists)
    }
}

private final class NoCompressDelegate: ZipCloudFileSystemDelegate, @unchecked Sendable {
    func zipCloudFileSystem(_ fileSystem: ZipCloudFileSystem, shouldCompressFileAtPath path: String) -> Bool {
        false
    }
}
#endif
