import Testing
import Foundation
@_spi(Testing) import EnsemblesCloudKit

// CloudKitFileSystem used to set up the cloud (create the record zone and the root
// directory record) from every initializer. An app that makes its file system at
// launch with sync off therefore still created a zone in the user's iCloud.
// The setup now runs through a gate: once, on first use (priming before a sync,
// or connect during an attach), and again after a failure. A real
// CloudKitFileSystem cannot be built in tests (CKContainer traps without
// entitlements), so the gate carries the behaviour and is tested here. That the
// initializers themselves make no request is not covered by a test; it is read
// in review and checked by hand against a CloudKit container.
@Suite("CloudKitSetupGate")
struct CloudKitSetupGateTests {

    struct SetupFailed: Error {}

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test("Setup runs once on first use and not again after it succeeds")
    func setupRunsOnce() async throws {
        let counter = Counter()
        let gate = CloudKitSetupGate()
        try await gate.ensureSetUp { counter.increment() }
        try await gate.ensureSetUp { counter.increment() }
        #expect(counter.count == 1)
        #expect(await gate.hasSucceeded)
    }

    @Test("A failed setup is tried again on the next use")
    func failedSetupIsRetried() async throws {
        let counter = Counter()
        let gate = CloudKitSetupGate()
        await #expect(throws: SetupFailed.self) {
            try await gate.ensureSetUp { counter.increment(); throw SetupFailed() }
        }
        #expect(await gate.hasSucceeded == false)
        try await gate.ensureSetUp { counter.increment() }
        #expect(counter.count == 2)
        #expect(await gate.hasSucceeded)
    }

    @Test("Callers that arrive while setup runs share that one run")
    func concurrentCallersShareOneRun() async throws {
        let counter = Counter()
        let gate = CloudKitSetupGate()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await gate.ensureSetUp {
                        counter.increment()
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(counter.count == 1)
    }

    @Test("Callers sharing a run that fails all see the error, and the next use retries")
    func sharedFailureReachesEveryCaller() async throws {
        let counter = Counter()
        let gate = CloudKitSetupGate()
        let failures = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    do {
                        try await gate.ensureSetUp {
                            counter.increment()
                            try await Task.sleep(for: .milliseconds(100))
                            throw SetupFailed()
                        }
                    } catch {
                        failures.increment()
                    }
                }
            }
        }
        #expect(counter.count == 1)
        #expect(failures.count == 4)
        try await gate.ensureSetUp { counter.increment() }
        #expect(counter.count == 2)
    }

    @Test("A setup done elsewhere (connect) counts, so priming does not repeat it")
    func noteSucceededSkipsLaterSetup() async throws {
        let counter = Counter()
        let gate = CloudKitSetupGate()
        await gate.noteSucceeded()
        try await gate.ensureSetUp { counter.increment() }
        #expect(counter.count == 0)
    }
}
