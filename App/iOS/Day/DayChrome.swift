import SwiftUI
import TrackexCore
import TrackexUI

/// The Day's navigation bar (docs/design/DESIGN.md, "Day view"): the date and its three readings as the title.
struct DayToolbar: ToolbarContent {
    let model: DayModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) { DayTitle(model: model) }
    }
}

/// Previous day and Next day at the leading end, Day details at the trailing end. Each control is a 44 pt
/// glass button. Day details covers this row at its medium height, so the sheet's own bar repeats the steps.
struct DayBottomBar: View {
    let model: DayModel
    let step: (LocalDay) -> Void
    let openDetails: () -> Void

    var body: some View {
        HStack(spacing: MagraSpace.s) {
            DayStepButton(model: model, direction: -1, step: step, identifier: "day.previous")
                .buttonStyle(.glass)
            DayStepButton(model: model, direction: 1, step: step, identifier: "day.next")
                .buttonStyle(.glass)
            Spacer(minLength: MagraSpace.s)
            if model.phase == .ready, !model.dayIsGone {
                Button(action: openDetails) {
                    Image(systemName: "chart.xyaxis.line")
                        .frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.glass)
                .tint(MagraColor.text)
                .accessibilityLabel("Day details")
                .accessibilityIdentifier("day.details")
            }
        }
        .padding(.horizontal, TrackexLayout.mapEdgeInset)
        .frame(minHeight: MagraLayout.minimumTapTarget)
        .environment(\.colorScheme, .dark)
    }
}

/// Previous day or Next day, disabled at the ends of the recorded days. The Day's bottom row and the Day
/// details sheet's bar both carry it.
struct DayStepButton: View {
    let model: DayModel
    let direction: Int
    let step: (LocalDay) -> Void
    let identifier: String

    var body: some View {
        let target = direction < 0 ? model.previousDay : model.nextDay
        Button {
            if let target { step(target) }
        } label: {
            Image(systemName: direction < 0 ? "chevron.backward" : "chevron.forward")
                .frame(width: MagraLayout.minimumTapTarget, height: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .disabled(target == nil)
        .accessibilityLabel(direction < 0 ? "Previous day" : "Next day")
        .accessibilityIdentifier(identifier)
    }
}

/// The navigation bar's title: the date, and under it "42.7 km · 1 h 15 min · Max 118 km/h", shortened to
/// fewer whole readings where the line does not fit (Day details has all of them). VoiceOver reads each
/// reading on its own with its full units.
struct DayTitle: View {
    let model: DayModel
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 0) {
            Text(TrackexDateText.dayTitle(model.day))
                .font(MagraType.cardTitle)
                .foregroundStyle(MagraColor.text)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("day.pill")
            if model.phase == .ready, !model.dayIsGone {
                summary
            }
        }
        // Bar titles stop growing where the system's own do.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private var summary: some View {
        let figures = DayFigure.all(model.stats, includeMean: false, locale: locale)
        return ViewThatFits(in: .horizontal) {
            line(figures)
            line(Array(figures.prefix(2)))
            line(Array(figures.prefix(1)))
        }
        .font(TrackexType.caption)
        .foregroundStyle(MagraColor.text2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("day.summary")
    }

    private func line(_ figures: [DayFigure]) -> some View {
        HStack(spacing: MagraSpace.xs) {
            ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
                if index > 0 {
                    Text(verbatim: "\u{00B7}").accessibilityHidden(true)
                }
                Text(figure.title == "Max speed" ? "Max \(figure.value)" : figure.value)
                    .accessibilityLabel(figure.title)
                    .accessibilityValue(figure.spoken)
            }
        }
        .fixedSize()
    }
}

/// Under the navigation bar, only while there is something to say: why a saved copy shows, and the deletion's
/// progress. A glass surface over the map; empty, it takes no room.
struct DayNotices: View {
    let model: DayModel

    var body: some View {
        if model.phase == .ready, !model.dayIsGone, model.fromCache || model.refreshFailed || model.deletionBanner != nil {
            VStack(spacing: MagraSpace.xs) {
                if model.fromCache {
                    let cause = model.cacheCause ?? .unreachable
                    Label(model.partial ? cause.partialDayCaption : cause.dayCaption, systemImage: cause.symbolName)
                        .font(TrackexType.caption).foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("day.cached")
                }
                if model.refreshFailed {
                    Label("Showing what was read before. The latest refresh failed.", systemImage: "exclamationmark.triangle")
                        .font(TrackexType.caption).foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("day.refreshFailed")
                }
                if let banner = model.deletionBanner {
                    Text(banner)
                        .font(TrackexType.caption).foregroundStyle(MagraColor.danger)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, MagraSpace.m)
            .padding(.vertical, MagraSpace.s)
            .frame(maxWidth: .infinity)
            .trackexFloatingSurface(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .environment(\.colorScheme, .dark)
            .accessibilityElement(children: .contain)
        }
    }
}
