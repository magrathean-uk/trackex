import SwiftUI
import TrackexUI

/// Shown on Home and in onboarding while a fresh install waits for its zones (DEC-062): tracking, the watch zone
/// list and imports wait until the zone backup arrives from iCloud Keychain, the owner adds zones, or chooses to
/// go on without them. Both choices are kept.
struct ZoneRestoreCard: View {
    let addZones: () -> Void
    /// True for "Start without zones", false for "No zones to restore".
    let choose: (_ startWithoutZones: Bool) -> Void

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
    }
}

/// The words of the restoring state, shared by Home, onboarding, Import and Diagnostics.
enum ZoneRestoreText {
    static let title = "Restoring zones"
    static let detail = "trackex is waiting for your zones from iCloud Keychain, so nothing inside them is recorded. "
        + "Tracking, watch zones and imports start when they arrive, when you add zones, or when you start without them."
    static let addZones = "Add zones"
    static let startWithoutZones = "Start without zones"
    static let noZonesToRestore = "No zones to restore"
}
