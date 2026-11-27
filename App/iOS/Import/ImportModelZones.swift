import Foundation
import TrackexImport

/// The zone gate on the import screen (DEC-055, DEC-062): on a fresh install imports wait until the zones are
/// restored or added, or the owner says to start without them.
extension ImportModel {
    var zonesSettled: Bool { zoneState == .settled }

    /// Reads the zone gate again (screen open, back from the zone editor, after a gate answer).
    func refreshZoneGate() async {
        zoneState = await runtime.zoneGate.state()
    }

    /// The gate's "Start without zones": kept; tracking, the watch and imports go on without zones.
    func startWithoutZones() async {
        runtime.zoneGate.startWithoutZones()
        await refreshZoneGate()
    }

    /// The gate's "No zones to restore": kept, so the gate stays open from now on.
    func noZonesToRestore() async {
        runtime.zoneGate.confirmNoZones()
        await refreshZoneGate()
    }

    /// False, with the gate state refreshed, while the zones are not settled; every preview and import checks it.
    func zonesReady() async -> Bool {
        await refreshZoneGate()
        guard zonesSettled else { return false }
        return await hubCanUndo()
    }

    /// Reads and previews the picked files once the gate, read again now rather than taken from the screen,
    /// is open (DEC-061).
    func startFileSelection(_ result: Result<[URL], Error>) {
        Task {
            guard !filesBlocked, await zonesReady() else { return }
            selectFiles(result)
        }
    }

    /// Import on the file previews, once the gate (read again now) is open.
    func confirmFilePreview() {
        Task {
            guard await zonesReady() else { return }
            confirmFiles()
        }
    }
}
