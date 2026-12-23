import Foundation

/// The zone restore on a fresh install (DEC-062): recording starts once the zones are settled.
extension AppModel {
    func zonesDidSettle() {
        guard !zonesSettled else { return }
        zonesSettled = true
        startTrackingIfAllowed()
    }

    /// "Start without zones" or "No zones to restore" on Home, onboarding or Diagnostics: kept, and tracking,
    /// the watch and imports go on at once.
    func chooseWithoutZones(startWithoutZones: Bool) {
        ZoneRestore.choose(startWithoutZones: startWithoutZones)
    }

    /// "Done adding zones" on the Restoring zones card: saving a zone alone never settles (N22 fix 3).
    func doneAddingZones() {
        ZoneRestore.doneAddingZones()
    }

    /// The exported zones file; deleted when the share sheet closes, or at the next launch.
    static var zonesExportFile: URL { FileManager.default.temporaryDirectory.appendingPathComponent("zones.json") }

    /// Writes the zones file `tools/e2e/day-check.sh` reads and returns its URL for the share sheet.
    func exportZones() async throws -> URL {
        let zones = try await environment.zones.zones()
        let url = Self.zonesExportFile
        try ZonesExport.data(zones.map(\.circle)).write(to: url, options: .atomic)
        return url
    }
}
