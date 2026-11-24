#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// The map's one top surface (`map.bar`, docs/design/DESIGN.md, "All-time map"): Previous, the
/// leading-aligned period title and day count, Next, a hairline divider and the trailing Status cell the
/// map screen supplies. All time has no step cells; at a boundary the step cell stays and is disabled.
/// The whole title and count area opens or closes the time strip.
///
/// It tries one line, then the count under the title; if that still does not fit, or at any
/// accessibility text size, the title and count take the full width in a first row and the step cells
/// (leading) and Status (trailing) share a second row. Every control keeps its own 44 pt cell; a
/// single-line bar draws a `TTLayout.compactBarHeight` capsule centred in its 44 pt row.
struct MapBar<Status: View>: View {
    @Bindable var model: MapModel
    let status: Status
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// VoiceOver focus on the period, set when escape closes the strip.
    @AccessibilityFocusState private var periodFocused: Bool

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    singleLine
                    countBelow
                    stacked
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("map.bar")
        .onChange(of: model.periodFocusRequest) { periodFocused = true }
    }

    // MARK: Layouts

    private var singleLine: some View {
        HStack(spacing: 0) {
            stepCell(-1)
            period(countBelow: false).fixedSize()
            Spacer(minLength: TTSpace.s)
            stepCell(1)
            divider
            status
        }
        .padding(.horizontal, hasSteps ? 0 : TTSpace.xs)
        .frame(minHeight: TTLayout.minimumTapTarget)
        .ttFloatingSurface(Capsule(), verticalInset: TTLayout.compactBarInset)
    }

    private var countBelow: some View {
        HStack(spacing: 0) {
            stepCell(-1)
            period(countBelow: true).fixedSize()
            Spacer(minLength: TTSpace.s)
            stepCell(1)
            divider
            status
        }
        .padding(.horizontal, hasSteps ? 0 : TTSpace.xs)
        .frame(minHeight: TTLayout.minimumTapTarget)
        .ttFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 0) {
            period(countBelow: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, TTSpace.m - (hasSteps ? 0 : TTSpace.xs))
            HStack(spacing: 0) {
                stepCell(-1)
                stepCell(1)
                Spacer(minLength: TTSpace.s)
                status
            }
        }
        .padding(.horizontal, hasSteps ? 0 : TTSpace.xs)
        .padding(.top, TTSpace.xs)
        .ttFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
    }

    // MARK: Parts

    private var hasSteps: Bool { model.filter.period != .allTime }

    /// The title, its disclosure chevron and the day count. The title and the count stay separate
    /// elements, so UI tests read the count as text; the whole area opens the strip.
    private func period(countBelow: Bool) -> some View {
        let layout = countBelow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: TTSpace.s))
        return layout {
            HStack(alignment: .firstTextBaseline, spacing: TTSpace.xs) {
                Text(model.filter.title)
                    .font(TTType.mapPill)
                    .foregroundStyle(Color.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)  // wraps, never truncates
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint(model.isStripOpen ? "Closes the time strip" : "Opens the time strip")
                    .accessibilityValue(model.isStripOpen ? "Expanded" : "Collapsed")
                    .accessibilityAction { model.isStripOpen.toggle() }
                    .accessibilityActions {
                        // A single day can be opened without finding its line on the map.
                        if model.filter.period == .day, let anchor = model.filter.anchor {
                            Button("Open day") { model.openedDay = anchor }
                        }
                    }
                    .accessibilityIdentifier("map.period")
                    .accessibilityFocused($periodFocused)
                Image(systemName: model.isStripOpen ? "chevron.up" : "chevron.down")
                    .font(TTType.stripLabel)
                    .foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            }
            Text(Self.dayCountText(model.visibleDays.count))
                .font(TTType.mapPillDetail)
                .foregroundStyle(Color.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("map.dayCount")
        }
        .padding(.horizontal, hasSteps ? 0 : TTSpace.s)
        .padding(.vertical, TTSpace.xs)
        .frame(minHeight: TTLayout.minimumTapTarget, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { model.isStripOpen.toggle() }
    }

    /// A 44 pt step cell, or nothing at All time.
    @ViewBuilder
    private func stepCell(_ direction: Int) -> some View {
        if hasSteps {
            let enabled = direction < 0 ? model.canStepBack : model.canStepForward
            Button { model.step(direction) } label: {
                Image(systemName: direction < 0 ? "chevron.left" : "chevron.right")
                    .font(TTType.bodyEmphasized)
                    .foregroundStyle(enabled ? Color.textPrimary : Color.textTertiary)
                    .frame(width: TTLayout.minimumTapTarget, height: TTLayout.minimumTapTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .accessibilityLabel("\(direction < 0 ? "Previous" : "Next") \(model.filter.period.title.lowercased())")
            .accessibilityIdentifier(direction < 0 ? "map.previous" : "map.next")
        }
    }

    /// The hairline before Status in a single-row bar.
    private var divider: some View {
        Rectangle()
            .fill(Color.hairline)
            .frame(width: 0.5, height: TTLayout.barDivider)
            .padding(.horizontal, TTSpace.xs)
            .accessibilityHidden(true)
    }

    /// "1 day", "12 days", "1,284 days" (grouped in the current locale).
    static func dayCountText(_ count: Int, locale: Locale = .autoupdatingCurrent) -> String {
        count == 1 ? "1 day" : "\(count.formatted(.number.locale(locale))) days"
    }
}

#endif
