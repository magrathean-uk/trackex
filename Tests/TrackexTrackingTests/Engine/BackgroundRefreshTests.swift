import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The log says whether iOS may start the app again in the background.
@MainActor
@Suite struct BackgroundRefreshTests {
    @MainActor
    private final class Setting {
        var value: BackgroundRefresh?
        init(_ value: BackgroundRefresh?) { self.value = value }
    }

    @Test func theLaunchLineCarriesTheSettingAndAForegroundLogsOnlyAChange() {
        let setting = Setting(.available), diagnostics = RecordingDiagnostics()
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource([], holdsOpen: true), sink: RecordingPointSink(), zones: ScriptedZones(),
            diagnostics: diagnostics, state: MemoryEngineState(), backgroundRefresh: { setting.value },
            bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.start(launch: .user)
        #expect(diagnostics.events(.launch).last?.fields["background_refresh"] == .string("available"))
        engine.recover(.foreground)
        #expect(!diagnostics.states().contains("background_refresh"))
        setting.value = .denied
        engine.recover(.foreground)
        engine.recover(.foreground)
        let changes = diagnostics.events(.session).filter { $0.fields["state"] == .string("background_refresh") }
        #expect(changes.map { $0.fields["background_refresh"] } == [.string("denied")])
        engine.stop()
    }
}
