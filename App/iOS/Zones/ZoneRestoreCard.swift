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
    @State private var status = ZoneRestore.backup?.status

    /// One list row: the words, then the choices as bordered system buttons, each its own target.
    var body: some View {
        let words = ZoneRestoreText.card(backup: status?.backup, zoneCount: zoneCount, refusal: status?.refusal)
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            Text(words.title)
                .font(MagraType.cardTitle)
                .foregroundStyle(MagraColor.text)
            Text(words.detail)
                .foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
            action(
                status?.refusal == nil ? ZoneRestoreText.addZones : ZoneRestoreText.reviewZones,
                id: "zones.restoring.add", addZones)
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
        .watchingZoneBackup($status)
    }

    private func action(_ title: String, id: String, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run)
            .trackexSecondaryAction(fullWidth: true)
            .accessibilityIdentifier(id)
    }
}

extension View {
    /// Keeps `status` current while the view is shown. A refused merge can start or end without the zone list
    /// changing, so it is read again each second.
    func watchingZoneBackup(_ status: Binding<ZoneBackup.Status?>) -> some View {
        task {
            while !Task.isCancelled {
                status.wrappedValue = ZoneRestore.backup?.status
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// The notice over the zone editor while the backup is refused: the zones are deleted there.
struct ZoneRefusalNotice: ViewModifier {
    @State private var status = ZoneRestore.backup?.status

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let status, let refusal = status.refusal {
                    VStack(alignment: .leading, spacing: MagraSpace.xs) {
                        Text(ZoneRestoreText.refusedTitle)
                            .font(MagraType.cardTitle)
                            .foregroundStyle(MagraColor.text)
                        Text(ZoneRestoreText.refusalDetail(refusal, settled: status.settled))
                            .font(MagraType.footnote)
                            .foregroundStyle(MagraColor.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(MagraSpace.m)
                    .background(.regularMaterial)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("zones.refused")
                }
            }
            .watchingZoneBackup($status)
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

    static let refusedTitle = "Backup zones not restored"
    static let reviewZones = "Review Zones"

    /// What a refused merge means now and what resolves it. A settled phone already records with its own zones;
    /// a fresh install has not started.
    static func refusalDetail(_ refusal: ZoneBackup.Refusal, settled: Bool) -> String {
        let maximum = ZoneLimitReached.maximum
        let kept = "This phone and your iCloud Keychain backup would hold more than \(maximum) zones together, "
            + "so nothing was restored. Both lists are kept as they are. "
        let now = settled
            ? "Only the zones on this phone apply, and changes to them are not backed up. "
            : "If you start now, only the zones on this phone apply. "
        let zones = refusal.excess == 1 ? "1 zone" : "\(refusal.excess) zones"
        let resolve = refusal.fixableHere
            ? "To restore the backup, delete \(zones) from this phone in Zones. Deleted zones are also removed "
                + "from the backup."
            : "Deleting zones here is not enough, because the backup holds more than \(maximum) zones that are not "
                + "on this phone. If another phone still has them, delete zones there until \(maximum) or fewer remain."
        return kept + now + resolve
    }

    /// The card's words. Only a phone that may still get zones back is told to wait for them: someone who never had
    /// any would wait for good.
    static func card(
        backup: ZoneBackup.Backup?, zoneCount: Int, refusal: ZoneBackup.Refusal? = nil
    ) -> (title: String, detail: String) {
        // A refusal stands until a merge is applied, also while a later read of the backup fails.
        if let refusal { return (placesTitle, refusalDetail(refusal, settled: false)) }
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
