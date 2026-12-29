import SwiftUI
import TrackexCore
import TrackexStore
import TrackexUI

/// Shown in Settings > Tracking while a fresh install waits for its zones (DEC-062): tracking, the watch zone
/// list and imports wait until the zone backup arrives from iCloud Keychain or the owner chooses: "Start Without
/// Zones", "No Zones to Restore", or "Done Adding Zones" once at least one zone exists. Saving a zone alone does
/// not settle (N22 fix 3). Every choice is kept.
struct ZoneRestoreCard: View {
    /// Watched for "Done Adding Zones", offered only once a zone exists.
    let zones: any ZoneStoring
    let addZones: () -> Void
    /// True for "Start Without Zones", false for "No Zones to Restore".
    let choose: (_ startWithoutZones: Bool) -> Void
    let doneAdding: () -> Void
    @State private var zoneCount = 0

    /// One list row: the words, then the choices as bordered system buttons, each its own target.
    var body: some View {
        let words = ZoneRestoreText.card(backup: ZoneRestore.backup?.status.backup, zoneCount: zoneCount)
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            Text(words.title)
                .font(MagraType.cardTitle)
                .foregroundStyle(MagraColor.text)
            Text(words.detail)
                .foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
            action(ZoneRestoreText.addZones, id: "zones.restoring.add", addZones)
            if zoneCount > 0 {
                action(ZoneRestoreText.doneAddingZones, id: "zones.restoring.done", doneAdding)
            }
            // "No Zones to Restore" is not offered beside it: both go on at once and adopt zones that arrive
            // later, so the card offers that choice once.
            action(ZoneRestoreText.startWithoutZones, id: "zones.restoring.start") { choose(true) }
        }
        .padding(.vertical, MagraSpace.xs)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("zones.restoring")
        .task {
            for await list in zones.updates() { zoneCount = list.count }
        }
    }

    private func action(_ title: String, id: String, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run)
            .trackexSecondaryAction(fullWidth: true)
            .accessibilityIdentifier(id)
    }
}

/// The words of the restoring state, shared by Home, onboarding, Import and Diagnostics.
enum ZoneRestoreText {
    static let title = "Restoring zones"
    static let detail = "Waiting for your zones from iCloud Keychain. Tracking, watch zones and imports wait until then."
    static let addZones = "Add Zones"
    static let doneAddingZones = "Done Adding Zones"
    static let startWithoutZones = "Start Without Zones"
    static let noZonesToRestore = "No Zones to Restore"

    static let placesTitle = "Places to leave out"
    static let noBackupDetail = "No zones were found in iCloud Keychain. Nothing is recorded until you add zones, "
        + "such as home or work, or start without them. Zones that arrive later still apply."
    static let addingDetail = "Recording starts when you choose Done Adding Zones."
    static let overLimitDetail = "Your zones from iCloud Keychain were not restored, because there would be more "
        + "than \(ZoneLimitReached.maximum). Both lists are kept as they are. If you start now, the zones that were "
        + "not restored do not apply."

    /// The card's words. Only a phone that may still get zones back is told to wait for them: someone who never had
    /// any would wait for good.
    static func card(backup: ZoneBackup.Backup?, zoneCount: Int) -> (title: String, detail: String) {
        if backup == .overLimit { return (placesTitle, overLimitDetail) }
        if zoneCount > 0 { return (placesTitle, addingDetail) }
        return backup == .empty ? (placesTitle, noBackupDetail) : (title, detail)
    }

    // First run, page 7 ("Places to leave out"): the same choices in the onboarding design's words.
    static let choosePlaces = "Choose Places"
    static let addZone = "Add a Zone"
    static let editZones = "Add or Edit Zones"
    static let noZonesYet = "No zones yet"
    static let unnamedZone = "Unnamed zone"

    /// A zone's name for a review row; a blank name reads as "Unnamed zone".
    static func displayName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? unnamedZone : trimmed
    }
}
