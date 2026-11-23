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
        VStack(alignment: .leading, spacing: TTSpace.m) {
            Text(ZoneRestoreText.title)
                .font(TTType.cardTitle)
                .foregroundStyle(Color.textPrimary)
            Text(ZoneRestoreText.detail)
                .font(TTType.bannerBody)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(ZoneRestoreText.addZones, action: addZones)
                .buttonStyle(CapsuleButtonStyle(height: TTLayout.minimumTapTarget))
                .accessibilityIdentifier("zones.restoring.add")
            if zoneCount > 0 {
                Button(ZoneRestoreText.doneAddingZones, action: doneAdding)
                    .buttonStyle(CapsuleButtonStyle(height: TTLayout.minimumTapTarget))
                    .accessibilityIdentifier("zones.restoring.done")
            }
            Button(ZoneRestoreText.startWithoutZones) { choose(true) }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                .accessibilityIdentifier("zones.restoring.start")
            Button(ZoneRestoreText.noZonesToRestore) { choose(false) }
                .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                .accessibilityIdentifier("zones.restoring.none")
        }
        .padding(TTSpace.cardPadding)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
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
}
