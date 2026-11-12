import Testing
@testable import TrackexUI

@Suite struct TrackexUIStubTests {
    @Test func stubName() { #expect(TrackexUIStub.name == "TrackexUI") }
}
