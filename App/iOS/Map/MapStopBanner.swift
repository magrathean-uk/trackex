import CoreLocation
import SwiftUI
import TrackexUI

/// Why tracking stopped, as the map's stop banner names it. The banner reads the Location setting the
/// shell's `Permissions` reports, so only permission causes appear and the `Watchdog` seam does not change.
enum MapStopCause: Equatable, Sendable {
    case whileUsing
    case locationOff
    case preciseOff

    /// The cause for a Location setting, or nil when nothing blocks tracking or Location was never asked
    /// (onboarding asks it). While Using wins over imprecise: both are fixed on the same Settings page.
    init?(_ setting: LocationSetting) {
        switch setting.authorisation {
        case .denied, .restricted: self = .locationOff
        case .authorizedWhenInUse: self = .whileUsing
        case .authorizedAlways:
            guard setting.accuracy == .reducedAccuracy else { return nil }
            self = .preciseOff
        case .notDetermined: return nil
        @unknown default: return nil
        }
    }

    /// The cause line under "Tracking stopped".
    var message: String {
        switch self {
        case .whileUsing: "Location is set to While Using"
        case .locationOff: "Location is off"
        case .preciseOff: "Precise location is off"
        }
    }
}

/// The pinned banner under the map's top row while tracking is stopped: the glyph, "Tracking stopped",
/// the cause and one Fix button. Every cause needs a permission change, so Fix opens iOS Settings.
struct MapStopBanner: View {
    let cause: MapStopCause
    let fix: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let border: CGFloat = 1

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous)
        HStack(spacing: TTSpace.m) {
            Image(systemName: "location.slash.fill")
                .imageScale(.large)
                .foregroundStyle(Color.statusError)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: TTSpace.xs / 2) {
                Text("Tracking stopped")
                    .font(TTType.bannerTitle)
                    .foregroundStyle(Color.textPrimary)
                Text(cause.message)
                    .font(TTType.bannerBody)
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityIdentifier("map.stopBanner.cause")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: fix) {
                Text("Fix")
                    .font(TTType.bannerTitle)
                    .foregroundStyle(Color.onFill)
                    .padding(.horizontal, TTSpace.l)
                    .padding(.vertical, TTSpace.s)
                    .background(Color.statusError, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Settings")
            .accessibilityIdentifier("map.stopBanner.fix")
        }
        .padding(TTSpace.m)
        .background(Color.statusError.opacity(TTOpacity.medium), in: shape)
        .background(surface, in: shape)
        .overlay { shape.strokeBorder(Color.statusError, lineWidth: Self.border) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.stopBanner")
    }

    /// The floating surface: the bar material, or opaque `surfaceRaised` with Reduce Transparency on.
    private var surface: AnyShapeStyle {
        reduceTransparency ? AnyShapeStyle(Color.surfaceRaised) : AnyShapeStyle(TTUI.barSurface)
    }
}
