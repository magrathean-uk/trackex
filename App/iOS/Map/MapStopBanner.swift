import CoreLocation
import SwiftUI
import TrackexUI

/// Why tracking stopped, as the map's stop row names it. The row reads the Location setting the shell's
/// `Permissions` reports, so only permission causes appear and the `Watchdog` seam does not change.
enum MapStopCause: Equatable, Sendable {
    case whileUsing
    case locationOff
    case preciseOff
    /// Location was never answered (onboarding was left without it).
    case notSetUp

    /// The cause for a Location setting, or nil when nothing blocks tracking. While Using wins over
    /// imprecise: both are fixed on the same Settings page.
    init?(_ setting: LocationSetting) {
        switch setting.authorisation {
        case .denied, .restricted: self = .locationOff
        case .authorizedWhenInUse: self = .whileUsing
        case .authorizedAlways:
            guard setting.accuracy == .reducedAccuracy else { return nil }
            self = .preciseOff
        case .notDetermined: self = .notSetUp
        @unknown default: return nil
        }
    }

    /// The cause after "Tracking stopped".
    var message: String {
        switch self {
        case .whileUsing: "Location is set to While Using"
        case .locationOff: "Location is off"
        case .preciseOff: "Precise location is off"
        case .notSetUp: "Location is not set up"
        }
    }
}

/// The stop row under the map bar while tracking is stopped (docs/design/DESIGN.md, "Stop row"): the
/// `location.slash.fill` glyph in `statusError`, "Tracking stopped", a middot and the cause, then Fix in
/// primary text on `surfaceControl`. Only the glyph is tinted. One line where it fits, then the cause under
/// the title, then Fix under the copy. It cannot be dismissed; Fix opens iOS Settings.
struct MapStopBanner: View {
    let cause: MapStopCause
    let fix: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    oneLine
                    causeBelow
                    stacked
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.stopBanner")
    }

    private var oneLine: some View {
        HStack(spacing: TTSpace.s) {
            glyph
            HStack(alignment: .firstTextBaseline, spacing: TTSpace.xs) {
                title
                Text(verbatim: "\u{00B7}").font(TTType.bannerBody).foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
                causeText
            }
            .fixedSize()
            Spacer(minLength: TTSpace.s)
            fixButton
        }
        .padding(.leading, TTSpace.m)
        .padding(.trailing, TTSpace.xs)
        .frame(minHeight: TTLayout.minimumTapTarget)
        .ttFloatingSurface(Capsule(), verticalInset: TTLayout.compactBarInset)
    }

    private var causeBelow: some View {
        HStack(spacing: TTSpace.s) {
            glyph
            VStack(alignment: .leading, spacing: 0) {
                title
                causeText
            }
            .fixedSize()
            Spacer(minLength: TTSpace.s)
            fixButton
        }
        .padding(.leading, TTSpace.m)
        .padding(.trailing, TTSpace.xs)
        .padding(.vertical, TTSpace.xs)
        .ttFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            HStack(alignment: .firstTextBaseline, spacing: TTSpace.s) {
                glyph
                VStack(alignment: .leading, spacing: 0) {
                    title
                    causeText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            fixButton
        }
        .padding(.horizontal, TTSpace.m)
        .padding(.vertical, TTSpace.s)
        .ttFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
    }

    private var glyph: some View {
        Image(systemName: "location.slash.fill")
            .font(TTType.bannerTitle)
            .foregroundStyle(Color.statusError)
            .accessibilityHidden(true)
    }

    private var title: some View {
        Text("Tracking stopped")
            .font(TTType.bannerTitle)
            .foregroundStyle(Color.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var causeText: some View {
        Text(cause.message)
            .font(TTType.bannerBody)
            .foregroundStyle(Color.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("map.stopBanner.cause")
    }

    /// Fix draws a small `surfaceControl` capsule inside its own 44 pt cell.
    private var fixButton: some View {
        Button(action: fix) {
            Text("Fix")
                .font(TTType.bannerTitle)
                .foregroundStyle(Color.textPrimary)
                .padding(.horizontal, TTSpace.m)
                .padding(.vertical, TTSpace.xs)
                .background(Color.surfaceControl, in: Capsule())
                .frame(minWidth: TTLayout.minimumTapTarget, minHeight: TTLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens Settings")
        .accessibilityIdentifier("map.stopBanner.fix")
    }
}
