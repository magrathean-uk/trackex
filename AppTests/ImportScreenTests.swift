import Testing
import TrackexImport
@testable import Trackex

/// The Import screen's scroll targets: a list finds a row only by an identifier equal in value and type.
@Suite @MainActor struct ImportScreenTests {
    @Test func eachTaskIsScrolledToByTheIdentifierItsRowCarries() {
        #expect(AnyHashable(ImportView.scrollID(for: .health)) == AnyHashable(ImportView.rowID(.health)))
        #expect(AnyHashable(ImportView.scrollID(for: .files)) == AnyHashable(ImportView.rowID(.files)))
        #expect(ImportView.scrollID(for: .zoneGate) == ImportView.gateID)
    }
}
