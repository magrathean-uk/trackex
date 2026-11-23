#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// The period pill at the top centre of the map: previous chevron, the period title with its day
/// count, next chevron. All time has no chevrons. Tapping the title opens or closes the time strip.
struct MapPeriodPill: View {
    @Bindable var model: MapModel

    var body: some View {
        HStack(spacing: TTSpace.xs / 2) {
            if hasChevrons {
                chevron("chevron.left", label: "Previous", enabled: model.canStepBack, identifier: "map.previous") {
                    model.step(-1)
                }
            }
            // The title and the count stay separate elements, so UI tests read the count as text;
            // the whole middle of the pill opens the strip.
            HStack(alignment: .firstTextBaseline, spacing: TTSpace.s - TTSpace.xs / 2) {
                Text(model.filter.title)
                    .font(TTType.mapPill)
                    .foregroundStyle(Color.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)  // wraps at large text sizes, never truncates
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(model.isStripOpen ? "Closes the time strip" : "Opens the time strip")
                    .accessibilityAction { model.isStripOpen.toggle() }
                    .accessibilityActions {
                        // A single day can be opened without finding its line on the map.
                        if model.filter.period == .day, let anchor = model.filter.anchor {
                            Button("Open day") { model.openedDay = anchor }
                        }
                    }
                    .accessibilityIdentifier("map.period")
                Text(Self.dayCountText(model.visibleDays.count))
                    .font(TTType.mapPillDetail)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .layoutPriority(-1)  // the count gives way before the title does
                    .accessibilityIdentifier("map.dayCount")
            }
            .padding(.horizontal, hasChevrons ? TTSpace.s : TTSpace.m + TTSpace.xs / 2)
            .frame(minHeight: TTLayout.pillHeight)
            .contentShape(Rectangle())
            .onTapGesture { model.isStripOpen.toggle() }
            if hasChevrons {
                chevron("chevron.right", label: "Next", enabled: model.canStepForward, identifier: "map.next") {
                    model.step(1)
                }
            }
        }
        .padding(.horizontal, TTSpace.xs)
        .frame(minHeight: TTLayout.pillHeight)
        .mapFloatingSurface(Capsule())
    }

    /// The chevron's layout width; its tap area is wider (see `chevron`).
    private static let chevronWidth: CGFloat = 32

    private var hasChevrons: Bool { model.filter.period != .allTime }

    private func chevron(
        _ systemImage: String, label: String, enabled: Bool, identifier: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .foregroundStyle(enabled ? Color.textPrimary : Color.textTertiary)
                .frame(width: Self.chevronWidth)
                .frame(minHeight: TTLayout.pillHeight)
                // The tap area is the 44 pt minimum, but it overflows the layout instead of widening the
                // pill, so a long title does not push the capsule under the status dot.
                .contentShape(Rectangle().inset(by: (Self.chevronWidth - TTLayout.minimumTapTarget) / 2))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("\(label) \(model.filter.period.title.lowercased())")
        .accessibilityIdentifier(identifier)
    }

    /// "1 day", "12 days", "1,284 days" (grouped in the current locale).
    static func dayCountText(_ count: Int, locale: Locale = .autoupdatingCurrent) -> String {
        count == 1 ? "1 day" : "\(count.formatted(.number.locale(locale))) days"
    }
}
#endif
