import Foundation
import TrackexImport

/// The notes shown after a confirmed Health run.
extension ImportModel {
    /// What to say once the run ended; nil when the report line says it all.
    static func healthNote(after r: HealthImportReport) -> String? {
        if r.rulesChanged {
            return "Zones or deleted days changed since the preview, so nothing more was imported. "
                + "Preview again to check the new counts."
        }
        if r.routesAlreadyImported > 0 { return alreadyImportedNote(r) }
        return r.routesSeen == 0 ? "Background import is on. New workout routes are added as Health records them." : nil
    }

    /// Previewed routes a background import took first: skipped here, and said so.
    private static func alreadyImportedNote(_ r: HealthImportReport) -> String {
        let n = r.routesAlreadyImported
        if n == r.routesSeen {
            return n == 1 ? "The previewed route had already been imported in the background."
                : "All \(n) previewed routes had already been imported in the background."
        }
        return "\(n) of the \(r.routesSeen) previewed routes had already been imported in the background, "
            + "so they were skipped."
    }
}
