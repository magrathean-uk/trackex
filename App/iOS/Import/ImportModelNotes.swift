import Foundation
import TrackexImport

/// The notes shown after a confirmed import.
extension ImportModel {
    /// What the run's stop means for the files: which went in, and which were not started.
    static func stopNote(_ result: GPXQueueResult, file: String) -> String? {
        let n = result.notStarted
        let rest = n == 0 ? "" : " \(n) later file\(n == 1 ? " was" : "s were") not started."
        let done = result.imported.isEmpty ? "" : " Imported in full: \(result.imported.joined(separator: ", "))."
        switch result.stop {
        case .cancelled?: return n == 0 ? nil : "Cancelled:\(rest)\(done)"
        case .failed?: return "\(file) could not be imported.\(rest)\(done)"
        case .stale?: return "Zones or deletions changed since the preview. Check the new counts and import again.\(done)"
        default: return nil
        }
    }

    /// What to say once the run ended; nil when the report line says it all.
    static func healthNote(after r: HealthImportReport) -> String? {
        // Set both for a real change and when the store's rules could not be read, so the note claims neither.
        if r.rulesChanged {
            let imported = r.routesImported == 0 ? "nothing was imported" : "nothing more was imported"
            return "Zones or deleted days changed since the preview, or Trackex could not check them, "
                + "so \(imported). Preview again to check the counts."
        }
        if let note = HealthAutomaticImport.unreadableNote(r) { return note }
        if r.routesAlreadyImported > 0 { return alreadyImportedNote(r) }
        // Nothing for an empty run: the footnote under the card already says new routes arrive in the background.
        return nil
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
