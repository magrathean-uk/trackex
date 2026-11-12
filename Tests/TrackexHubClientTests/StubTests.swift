import Testing
@testable import TrackexHubClient

@Suite struct TrackexHubClientStubTests {
    @Test func stubName() { #expect(TrackexHubClientStub.name == "TrackexHubClient") }
}
