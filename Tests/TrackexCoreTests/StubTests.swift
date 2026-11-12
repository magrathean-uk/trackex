import Testing
@testable import TrackexCore

@Suite struct TrackexCoreStubTests {
    @Test func stubName() { #expect(TrackexCoreStub.name == "TrackexCore") }
}
