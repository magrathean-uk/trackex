import SwiftUI
import TrackexCore
import TrackexUI

/// Shown on Home and in onboarding while a fresh install waits for its zones (DEC-062): tracking, the watch zone
/// list and imports wait until the zone backup arrives from iCloud Keychain or the owner chooses: "Start without
/// zones", "No zones to restore", or "Done adding zones" once at least one zone exists. Saving a zone alone does
/// not settle (N22 fix 3). Every choice is kept.
struct ZoneRestoreCard: View {
    /// Watched for "Done adding zones", offered only once a zone exists.
    let zones: any ZoneStoring
    let addZones: () -> Void
    /// True for "Start without zones", false for "No zones to restore".
    let choose: (_ startWithoutZones: Bool) -> Void
    let doneAdding: () -> Void
    @State private var zoneCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            Text(ZoneRestoreText.title)
                .font(MagraType.cardTitle)
                .foregroundStyle(Color.textPrimary)
            Text(ZoneRestoreText.detail)
                .font(TrackexType.bannerBody)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(ZoneRestoreText.addZones, action: addZones)
                .buttonStyle(CapsuleButtonStyle(height: MagraLayout.minimumTapTarget))
                .accessibilityIdentifier("zones.restoring.add")
            if zoneCount > 0 {
                Button(ZoneRestoreText.doneAddingZones, action: doneAdding)
                    .buttonStyle(CapsuleButtonStyle(height: MagraLayout.minimumTapTarget))
                    .accessibilityIdentifier("zones.restoring.done")
            }
            Button(ZoneRestoreText.startWithoutZones) { choose(true) }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: MagraLayout.minimumTapTarget))
                .accessibilityIdentifier("zones.restoring.start")
            Button(ZoneRestoreText.noZonesToRestore) { choose(false) }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: MagraLayout.minimumTapTarget))
                .accessibilityIdentifier("zones.restoring.none")
        }
        .padding(MagraSpace.cardPadding)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("zones.restoring")
        .task {
            for await list in zones.updates() { zoneCount = list.count }
        }
    }
}

/// The words of the restoring state, shared by Home, onboarding, Import and Diagnostics.
enum ZoneRestoreText {
    static let title = "Restoring zones"
    static let detail = "trackex is waiting for your zones from iCloud Keychain, so nothing inside them is recorded. "
        + "Tracking, watch zones and imports start when they arrive, when you are done adding zones, "
        + "or when you start without them."
    static let addZones = "Add zones"
    static let doneAddingZones = "Done adding zones"
    static let startWithoutZones = "Start without zones"
    static let noZonesToRestore = "No zones to restore"

    // First run, page 7 ("Places to leave out"): the same choices in the onboarding design's words.
    static let choosePlaces = "Choose places"
    static let addZone = "Add a zone"
    static let editZones = "Add or edit zones"
    static let noZonesYet = "No zones yet"
    static let noZonesYetDetail = "Add one on the map, or go back to start without zones."
    static let unnamedZone = "Unnamed zone"

    /// A zone's radius for a review row: "150 m", "1.5 km" (at most two decimals, none when whole).
    static func radius(_ metres: Double) -> String {
        guard metres >= 1000 else { return "\(Int(metres.rounded())) m" }
        return "\((metres / 1000).formatted(.number.precision(.fractionLength(0...2)))) km"
    }

    /// A zone's name for a review row; a blank name reads as "Unnamed zone".
    static func displayName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? unnamedZone : trimmed
    }
}
