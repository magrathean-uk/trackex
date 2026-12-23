import Foundation
import TrackexImport

/// The report of this screen's imports: bounded, and each line as one concise result (#308).
extension ImportModel {
    /// Puts the newest result first and drops the oldest past the window.
    func addReport(_ line: ImportReportLine) {
        report = ImportReportWindow.trimmed([line] + report)
    }

    func healthLine(_ r: HealthImportReport) -> ImportReportLine {
        var line = ImportReportLine(
            title: "Health", read: r.routesImported, readUnit: "routes", kept: r.stored,
            droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates,
            overlapping: r.overlapping, skipped: r.skipped)
        if r.cancelled {
            let total = r.routesSeen - r.routesAlreadyImported
            line.cancelledNote = "Cancelled: \(r.routesImported) of \(total) routes were imported first. "
                + "The rest is imported next time."
        }
        return line
    }
}

extension ImportReportLine {
    var summary: ImportResultSummary {
        ImportResultSummary(
            title: title, readUnit: readUnit, read: read, kept: kept, droppedInZone: droppedInZone,
            droppedByTombstone: droppedByTombstone, duplicates: duplicates, overlapping: overlapping, skipped: skipped,
            partialNote: cancelledNote)
    }
}
