import Testing
import Foundation
import CloudKit
@_spi(Testing) import EnsemblesCloudKit

// The CloudKit file system makes the root directory record when it is missing.
// It treated ANY failed fetch as "missing" and saved a new root. For a root that
// exists, a passing error (network, throttling, a busy zone) then became a failed
// save (`serverRecordChanged`), which, now that setup runs on the first sync of a
// launch, would fail that sync. The save could not overwrite the root (it is sent
// with `.ifServerRecordUnchanged`), so no data was at risk. Now only `unknownItem`
// means missing, and a save that lost to an existing root counts as success.
@Suite("CloudKitRootDirectoryPolicy")
struct CloudKitRootDirectoryPolicyTests {

    private let zone = CKRecordZone.ID(zoneName: "zone", ownerName: CKCurrentUserDefaultName)
    private var rootID: CKRecord.ID { CKRecord.ID(recordName: "CDEFileSystemNode_/", zoneID: zone) }

    private func serverRecordChanged(holding record: CKRecord) -> CKError {
        CKError(.serverRecordChanged, userInfo: [CKRecordChangedErrorServerRecordKey: record])
    }

    // MARK: Fetch

    @Test("Only unknownItem means the root directory is missing")
    func onlyUnknownItemMeansMissing() {
        #expect(CloudKitResultPolicy.rootDirectoryIsMissing(afterFetchError: CKError(.unknownItem)))
        for code: CKError.Code in [.networkFailure, .networkUnavailable, .requestRateLimited, .zoneBusy, .serviceUnavailable, .notAuthenticated, .serverRecordChanged] {
            #expect(!CloudKitResultPolicy.rootDirectoryIsMissing(afterFetchError: CKError(code)), "code \(code.rawValue)")
        }
        #expect(!CloudKitResultPolicy.rootDirectoryIsMissing(afterFetchError: CocoaError(.fileReadUnknown)))
    }

    // MARK: Save

    @Test("A save that lost to an existing root returns the server's root")
    func lostSaveReturnsServerRoot() {
        let existing = CKRecord(recordType: "CDEFileSystemNode", recordID: rootID)
        let found = CloudKitResultPolicy.existingRootDirectory(afterSaveError: serverRecordChanged(holding: existing), recordID: rootID)
        #expect(found?.recordID == rootID)
    }

    @Test("The same answer when the conflict arrives wrapped in a partial failure")
    func lostSaveInsidePartialFailure() {
        let existing = CKRecord(recordType: "CDEFileSystemNode", recordID: rootID)
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [rootID: serverRecordChanged(holding: existing)] as NSDictionary])
        #expect(CloudKitResultPolicy.existingRootDirectory(afterSaveError: partial, recordID: rootID)?.recordID == rootID)
    }

    @Test("Any other save failure is not taken as an existing root")
    func otherSaveFailuresRethrow() {
        let other = CKRecord.ID(recordName: "other", zoneID: zone)
        let existing = CKRecord(recordType: "CDEFileSystemNode", recordID: other)
        #expect(CloudKitResultPolicy.existingRootDirectory(afterSaveError: CKError(.networkFailure), recordID: rootID) == nil)
        #expect(CloudKitResultPolicy.existingRootDirectory(afterSaveError: CKError(.serverRecordChanged), recordID: rootID) == nil, "no server record attached")
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [other: serverRecordChanged(holding: existing)] as NSDictionary])
        #expect(CloudKitResultPolicy.existingRootDirectory(afterSaveError: partial, recordID: rootID) == nil, "conflict on another record")
    }
}
