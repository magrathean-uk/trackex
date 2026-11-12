import Testing
@testable import TrackexStore

@Suite struct TrackexStoreStubTests {
    @Test func stubName() { #expect(TrackexStoreStub.name == "TrackexStore") }
}
