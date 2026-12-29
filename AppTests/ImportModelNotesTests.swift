import Testing
import TrackexImport
@testable import Trackex

/// The note after a confirmed Health import whose rules check did not pass.
@Suite @MainActor struct ImportModelNotesTests {
    /// The report cannot tell a change from a failed read (#180), so the note must not claim a change happened.
    @Test func aRulesCheckThatDidNotPassDoesNotClaimAChange() {
        var report = HealthImportReport()
        report.rulesChanged = true
        #expect(ImportModel.healthNote(after: report)
            == "Zones or deleted days changed since the preview, or Trackex could not check them, "
            + "so nothing was imported. Preview again to check the counts.")
    }

    @Test func aRunStoppedPartWayDoesNotSayNothingWasImported() {
        var report = HealthImportReport()
        report.rulesChanged = true
        report.routesImported = 1
        #expect(ImportModel.healthNote(after: report)
            == "Zones or deleted days changed since the preview, or Trackex could not check them, "
            + "so nothing more was imported. Preview again to check the counts.")
    }
}
