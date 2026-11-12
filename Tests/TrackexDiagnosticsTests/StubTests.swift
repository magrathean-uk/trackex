import Testing
@testable import TrackexDiagnostics

@Suite struct TrackexDiagnosticsStubTests {
    @Test func stubName() { #expect(TrackexDiagnosticsStub.name == "TrackexDiagnostics") }
}
