import Testing
@testable import TrackexHistory

@Suite struct TrackexHistoryStubTests {
    @Test func stubName() { #expect(TrackexHistoryStub.name == "TrackexHistory") }
}
