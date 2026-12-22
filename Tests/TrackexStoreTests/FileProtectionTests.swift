import Foundation
import Testing
@testable import TrackexStore

/// The store's explicit data-protection class (item 10C): background writes happen while the phone is locked.
@Suite struct FileProtectionTests {
    /// Only the chosen class is checked here: the host build does not write the attribute (it is applied on iOS only,
    /// see `PhoneStore.protect(directoryOf:)`), so whether a locked phone really opens the store needs a device check.
    @Test func theChosenProtectionClassIsAfterFirstUnlockNotOnlyWhileUnlocked() {
        #expect(PhoneStore.fileProtection == .completeUntilFirstUserAuthentication)
        #expect(PhoneStore.fileProtection != .complete)
    }

    @Test func openingAFileStoreStillWorksAndReopens() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("trackex.sqlite").path
        #expect(try PhoneStore(path: path).isFreshInstall())
        #expect(try PhoneStore(path: path).isFreshInstall())
    }
}
