import Testing
@testable import TrackexImport

@Suite struct TrackexImportStubTests {
    @Test func stubName() { #expect(TrackexImportStub.name == "TrackexImport") }
}
