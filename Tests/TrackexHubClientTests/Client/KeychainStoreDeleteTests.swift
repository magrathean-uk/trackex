import Foundation
import Security
import Testing
@testable import TrackexHubClient

/// Reset deletes (fix1210): a delete matches the item whatever its synchronisable flag, and only success or a
/// missing item count as done.
@Suite struct KeychainStoreDeleteTests {
    @Test(arguments: [false, true]) func deleteMatchesAnySynchronisableFlag(synchronizable: Bool) {
        let store = KeychainStore(service: "test.service", synchronizable: synchronizable)
        let query = store.deleteQuery("zones")
        #expect(query[kSecAttrSynchronizable as String] as? String == kSecAttrSynchronizableAny as String)
        #expect(query[kSecAttrService as String] as? String == "test.service")
        #expect(query[kSecAttrAccount as String] as? String == "zones")
        #expect(query[kSecAttrAccessible as String] == nil, "accessibility would narrow the match")
    }

    @Test(arguments: [errSecSuccess, errSecItemNotFound]) func doneStatuses(status: OSStatus) throws {
        try KeychainStore.checkDelete(status)
    }

    @Test(arguments: [errSecMissingEntitlement, errSecInteractionNotAllowed, errSecParam])
    func otherStatusesCarryTheirCode(status: OSStatus) {
        #expect(throws: KeychainStoreError.status(status)) { try KeychainStore.checkDelete(status) }
    }
}
