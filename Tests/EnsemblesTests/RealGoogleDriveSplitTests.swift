import Testing
import Foundation
import CoreData
@_spi(Testing) import Ensembles
@_spi(Testing) import EnsemblesGoogleDrive

/// Runs only with a real Google Drive access token in `ENSEMBLES_GDRIVE_TEST_TOKEN`
/// (scope `drive.file`), for example:
///
///     "$CONCERTINA_CLI" run ENSEMBLES_GDRIVE_TEST_TOKEN -- swift test --filter RealGoogleDriveSplit
///
/// Each test uses new scratch ensemble names (`EnsScratchGD…`) and removes every root
/// folder with those names at the end, also when it fails. It prints `RESULT` lines.
/// The token is never printed.
private let realToken = ProcessInfo.processInfo.environment["ENSEMBLES_GDRIVE_TEST_TOKEN"]
private let realRounds = Int(ProcessInfo.processInfo.environment["ENSEMBLES_GDRIVE_TEST_ROUNDS"] ?? "") ?? 5

extension SyncTests {
@Suite("RealGoogleDriveSplit", .serialized, .enabled(if: realToken != nil))
@MainActor
struct RealGoogleDriveSplitTests {

    @Test("Real Drive: two devices that attach at the same moment end equal")
    func simultaneousAttachOnRealDrive() async throws {
        let token = try #require(realToken)
        let drive = RealDrive(token: token)
        let stamp = Int(Date().timeIntervalSince1970)
        var failures = 0
        for round in 1...realRounds {
            let identifier = "EnsScratchGD-\(stamp)-\(round)"
            var ok = false
            do {
                ok = try await runRound(token: token, identifier: identifier, round: round)
            } catch {
                print("RESULT round=\(round) threw \(error)")
            }
            do {
                try await drive.removeAllFolders(named: identifier)
            } catch {
                print("RESULT round=\(round) cleanup failed: \(error)")
                ok = false
            }
            if !ok { failures += 1 }
        }
        #expect(failures == 0, "\(failures) of \(realRounds) rounds did not end equal")
    }

    @Test("Real Drive: two devices on a split Drive end equal and stay attached")
    func forcedSplitOnRealDrive() async throws {
        let token = try #require(realToken)
        let drive = RealDrive(token: token)
        let identifier = "EnsScratchGDSplit-\(Int(Date().timeIntervalSince1970))"
        var caught: (any Error)?
        var firstFolder: String?
        do {
            try await forcedSplit(token: token, drive: drive, identifier: identifier) { firstFolder = $0 }
        } catch {
            caught = error
        }
        // Every removal runs; the test's own error comes first.
        var cleanupError: (any Error)?
        for name in [identifier, identifier + "-hidden"] {
            do { try await drive.removeAllFolders(named: name) } catch { cleanupError = cleanupError ?? error }
        }
        if let firstFolder {
            // Also by ID, in case the listing does not show it yet.
            do { try await drive.remove(firstFolder) } catch { cleanupError = cleanupError ?? error }
        }
        if let caught { throw caught }
        if let cleanupError { throw cleanupError }
    }

    private func forcedSplit(token: String, drive: RealDrive, identifier: String,
                             noteFirstFolder: (String) -> Void) async throws {
        let stack = SyncTestStack(rootDirectory: nil, ensembleIdentifier: identifier, cloudFileSystems: (
            GoogleDriveCloudFileSystem(accessToken: token),
            GoogleDriveCloudFileSystem(accessToken: token)))
        stack.insertParent(name: "made-on-1", in: stack.context1)
        stack.save(stack.context1)
        stack.insertParent(name: "made-on-2", in: stack.context2)
        stack.save(stack.context2)

        // The state the race leaves: device 1's folder is out of sight while device 2
        // attaches, so device 2 makes its own copy; then both have the same name.
        try await stack.ensemble1.attachPersistentStore()
        let first = try await drive.waitForFolders(named: identifier) { $0.count == 1 }
        try #require(first.count == 1, "device 1's folder is listed")
        noteFirstFolder(first[0])
        try await drive.rename(first[0], to: identifier + "-hidden")
        _ = try await drive.waitForFolders(named: identifier) { $0.isEmpty }
        try await stack.ensemble2.attachPersistentStore()
        try await drive.rename(first[0], to: identifier)
        let copies = try await drive.waitForFolders(named: identifier) { $0.count == 2 }.count

        var errors: [String] = []
        for _ in 0..<3 {
            try await Task.sleep(for: .seconds(3))
            do { try await stack.syncChanges() } catch { errors.append("sync: \(error)") }
        }
        let names1 = stack.fetchParents(in: stack.context1).compactMap { $0.value(forKey: "name") as? String }.sorted()
        let names2 = stack.fetchParents(in: stack.context2).compactMap { $0.value(forKey: "name") as? String }.sorted()

        var relaunchAttached = false
        if let reopened = stack.reopenEnsemble1(cloudFileSystem: GoogleDriveCloudFileSystem(accessToken: token)) {
            do { try await reopened.sync() } catch { errors.append("relaunch sync: \(error)") }
            relaunchAttached = reopened.isAttached
        }
        print("RESULT forcedSplit ensembleFolders=\(copies) device1=\(names1) device2=\(names2) relaunchAttached=\(relaunchAttached) errors=\(errors)")

        #expect(copies == 2, "the split was made")
        #expect(names1 == ["made-on-1", "made-on-2"])
        #expect(names2 == names1)
        #expect(relaunchAttached)
        #expect(errors.isEmpty)
    }

    private func runRound(token: String, identifier: String, round: Int) async throws -> Bool {
        let drive = RealDrive(token: token)
        let stack = SyncTestStack(rootDirectory: nil, ensembleIdentifier: identifier, cloudFileSystems: (
            GoogleDriveCloudFileSystem(accessToken: token),
            GoogleDriveCloudFileSystem(accessToken: token)))
        stack.insertParent(name: "made-on-1", in: stack.context1)
        stack.save(stack.context1)
        stack.insertParent(name: "made-on-2", in: stack.context2)
        stack.save(stack.context2)

        async let attach1: Void = stack.ensemble1.attachPersistentStore()
        async let attach2: Void = stack.ensemble2.attachPersistentStore()
        var errors: [String] = []
        do { _ = try await (attach1, attach2) } catch { errors.append("attach: \(error)") }

        // Drive's listing catches up within seconds; sync a few times with pauses.
        for _ in 0..<3 {
            try await Task.sleep(for: .seconds(3))
            do { try await stack.syncChanges() } catch { errors.append("sync: \(error)") }
        }
        // Counted after the pauses, so a copy the listing was slow to show is in it.
        let copies = try await drive.folderIDs(named: identifier).count
        let names1 = stack.fetchParents(in: stack.context1).compactMap { $0.value(forKey: "name") as? String }.sorted()
        let names2 = stack.fetchParents(in: stack.context2).compactMap { $0.value(forKey: "name") as? String }.sorted()
        let equal = names1 == ["made-on-1", "made-on-2"] && names2 == names1

        // A relaunch of device 1 with a file system that knows no IDs.
        var relaunchAttached = false
        if let reopened = stack.reopenEnsemble1(cloudFileSystem: GoogleDriveCloudFileSystem(accessToken: token)) {
            do { try await reopened.sync() } catch { errors.append("relaunch sync: \(error)") }
            relaunchAttached = reopened.isAttached
        }
        print("RESULT round=\(round) ensembleFolders=\(copies) equal=\(equal) device1=\(names1) device2=\(names2) relaunchAttached=\(relaunchAttached) errors=\(errors)")
        return equal && relaunchAttached && errors.isEmpty
    }
}
}

/// Direct Drive REST calls for counting, renaming and cleaning up a test's folders.
private struct RealDrive {
    let token: String

    struct HTTPError: Error, CustomStringConvertible {
        let operation: String
        let status: Int
        var description: String { "Drive \(operation) answered HTTP \(status)" }
    }

    private func send(_ request: URLRequest, _ operation: String, expecting: Set<Int>) async throws -> Data {
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard expecting.contains(status) else { throw HTTPError(operation: operation, status: status) }
        return data
    }

    /// The IDs of the root folders named exactly `name`. Throws on any HTTP failure, so
    /// an expired token is not read as "no folders".
    func folderIDs(named name: String) async throws -> [String] {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: "'root' in parents and name='\(name)' and mimeType='application/vnd.google-apps.folder' and trashed=false"),
            URLQueryItem(name: "fields", value: "files(id,name)"),
        ]
        let data = try await send(URLRequest(url: comps.url!), "list", expecting: [200])
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let files = json?["files"] as? [[String: Any]] ?? []
        return files.filter { ($0["name"] as? String) == name }.compactMap { $0["id"] as? String }
    }

    /// Asks again every second, up to 30 s, until `condition` holds (Drive's listing lags).
    func waitForFolders(named name: String, until condition: @Sendable ([String]) -> Bool) async throws -> [String] {
        var ids = try await folderIDs(named: name)
        for _ in 0..<30 where !condition(ids) {
            try await Task.sleep(for: .seconds(1))
            ids = try await folderIDs(named: name)
        }
        return ids
    }

    func rename(_ id: String, to newName: String) async throws {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)")!)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["name": newName])
        _ = try await send(request, "rename", expecting: [200])
    }

    /// Removes every root folder named exactly `name`, and what is in it.
    func removeAllFolders(named name: String) async throws {
        for id in try await folderIDs(named: name) {
            try await remove(id)
        }
    }

    /// Removes one item by ID; one that is gone already is no error.
    func remove(_ id: String) async throws {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(id)")!)
        request.httpMethod = "DELETE"
        _ = try await send(request, "delete", expecting: [204, 404])
    }
}
