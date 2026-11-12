import Testing
@testable import TrackexTracking

@Suite struct TrackexTrackingStubTests {
    @Test func stubName() { #expect(TrackexTrackingStub.name == "TrackexTracking") }
}
