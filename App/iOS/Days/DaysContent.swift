import SwiftUI
import TrackexCore
import TrackexUI

/// The Days list (`days.list`): a grouped system list with the data state, the optional summary, then one
/// section per month. Each row is a navigation link that pushes `link(date)` on the stack around it.
struct DaysContent<Destination: Hashable>: View {
    let days: DaysModel
    let showSummary: Bool
    /// Points still on the phone, for the empty state's wording.
    let pendingPoints: Int
    /// The Settings chooser's text rows (date and distance) instead of Days rows with thumbnails.
    var textRows = false
    /// The navigation value a date's row pushes.
    let link: (LocalDay) -> Destination
    /// Opens Settings > Hub, from the saved notice when pairing is needed.
    var openHub: (() -> Void)?
    /// A retry or refresh asked for; the next finished read is announced once.
    @State private var announceNext = false

    var body: some View {
        ScrollViewReader { proxy in
            list.modifier(DaysJump(days: days.phase == .ready ? days.days : [], proxy: proxy))
        }
    }

    private var list: some View {
        List {
            if days.phase == .ready { ready }
        }
        .accessibilityIdentifier("days.list")
        .overlay { state }
        .refreshable {
            announceNext = true
            await days.load()
            HistoryChanges.post(sender: days)
        }
        .accessibilityAction(named: "Refresh") { retry() }
        .onChange(of: days.revision) {
            guard announceNext else { return }
            announceNext = false
            let text = days.phase == .failed ? unavailable.title : "Days updated"
            AccessibilityNotification.Announcement(text).post()
        }
    }

    /// Loading, unavailable or empty over the empty list, so pull to refresh keeps working.
    @ViewBuilder private var state: some View {
        switch days.phase {
        case .loading:
            DaysMessage(identifier: "days.loading", symbol: nil, title: "Loading days", detail: nil, retry: nil)
        case .failed:
            let message = unavailable
            DaysMessage(
                identifier: "days.unavailable", symbol: message.symbol, title: message.title,
                detail: message.detail, retry: { retry() }, openHub: message.needsPairing ? openHub : nil)
        case .ready:
            if days.days.isEmpty, !days.isSaved {
                DaysMessage(
                    identifier: "days.empty", symbol: "calendar", title: "No days yet",
                    detail: pendingPoints > 0 ? "Your first points are waiting to upload." : nil,
                    retry: nil)
            }
        }
    }

    private var unavailable: DaysStateText.Message {
        DaysStateText.unavailable(offline: days.offline, cause: days.cacheCause, held: days.held)
    }

    private func retry() {
        announceNext = true
        Task { await days.load() }
        HistoryChanges.post(sender: days)
    }

    @ViewBuilder private var ready: some View {
        if days.isSaved {
            Section {
                DaysSavedNotice(
                    cause: days.cacheCause, offline: days.offline, fetchedAt: days.fetchedAt,
                    empty: days.days.isEmpty, openHub: openHub)
            }
        }
        if !days.days.isEmpty {
            if showSummary { DaysSummarySections(summary: days.summary()) }
            ForEach(days.months) { month in
                Section(DaysText.month(month)) {
                    ForEach(month.days, id: \.date) { day in
                        NavigationLink(value: link(day.date)) {
                            if textRows {
                                ChooseDayRow(day: day)
                            } else {
                                DayRow(
                                    day: day, thumbnail: days.thumbnailContent[day.date],
                                    geometryPending: days.geometryPending, geometryUnavailable: days.thumbnailUnavailable(day))
                            }
                        }
                        .accessibilityIdentifier("days.row")
                    }
                }
            }
        }
    }
}

/// A value and its unit split at the last space ("12.4 km" gives "12.4" and "km"); a text with more than one
/// space ("1 h 15 min") stays whole.
enum FigureText {
    static func split(_ text: String) -> (value: String, unit: String?) {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2 else { return (text, nil) }
        return (String(parts[0]), String(parts[1]))
    }

    /// "Unavailable" in place of the dash a missing speed shows.
    static func speed(_ metresPerSecond: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let metresPerSecond, metresPerSecond >= 0 else { return "Unavailable" }
        return DaysText.speed(metresPerSecond, locale: locale)
    }
}

/// One date: thumbnail, date, duration and Max speed, and the distance trailing; the link around it adds the
/// disclosure. Read as one element.
struct DayRow: View {
    let day: DaySummary
    /// The day's prepared route; nil while its geometry has not arrived.
    let thumbnail: DayThumbnailContent?
    /// True while routes are still being read or prepared, which is what a missing `thumbnail` then means (#302).
    let geometryPending: Bool
    /// True when a missing `thumbnail` means that the route or the zones could not be read.
    let geometryUnavailable: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: MagraSpace.m) {
            if !dynamicTypeSize.isAccessibilitySize {
                DayThumbnail(content: thumbnail, geometryPending: geometryPending, geometryUnavailable: geometryUnavailable)
            }
            VStack(alignment: .leading, spacing: MagraSpace.stack) {
                Text(DaysText.rowDate(day.date))
                    .font(MagraType.bodyEmphasized)
                    .foregroundStyle(MagraColor.text)
                readings
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !dynamicTypeSize.isAccessibilitySize, !day.figuresPending {
                distance
            }
        }
        .padding(.vertical, MagraSpace.xs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DaysText.rowLabel(day) + hiddenNote)
    }

    /// Said for a route that a zone or deleted area hides in whole or in part, which the tile shows by its badge.
    private var hiddenNote: String {
        switch DayThumbnailState.resolve(content: thumbnail, geometryPending: geometryPending) {
        case .hidden: ", route hidden by your zones"
        case .clipped: ", route partly hidden by your zones"
        default: ""
        }
    }

    private var distance: some View {
        let parts = FigureText.split(DaysText.distance(day.distanceMetres))
        return MagraValueText(value: parts.value, unit: parts.unit, font: MagraType.bodyEmphasized)
    }

    @ViewBuilder private var readings: some View {
        let max = FigureText.speed(day.maxSpeed)
        if day.figuresPending {
            reading(DaysText.updating)
        } else if dynamicTypeSize.isAccessibilitySize {
            reading("Distance \(DaysText.distance(day.distanceMetres))")
            reading("Duration \(DaysText.duration(day.durationSeconds))")
            reading(day.maxSpeed == nil || max == "Unavailable" ? "Max speed unavailable" : "Max \(max)")
        } else {
            reading(
                "\(DaysText.duration(day.durationSeconds)) \u{00B7} "
                    + (max == "Unavailable" ? "Max speed unavailable" : "Max \(max)"))
        }
    }

    private func reading(_ text: String) -> some View {
        Text(text)
            .font(MagraType.caption)
            .foregroundStyle(MagraColor.text2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One compact row for this month above the newest days, with this year and the three records one tap away
/// (`DaysSummaryPlan`, #302): on a short phone the recent routes stay on the first screen, and nothing is removed.
struct DaysSummarySections: View {
    let summary: DaysSummary
    @State private var showMore = false

    var body: some View {
        let plan = DaysSummaryPlan.make(updating: summary.updating)
        Section {
            ForEach(plan.headline, id: \.self) { row in
                content(row).accessibilityIdentifier("days.summary")
            }
            if !plan.more.isEmpty {
                DisclosureGroup("This year and records", isExpanded: $showMore) {
                    ForEach(plan.more, id: \.self) { content($0) }
                }
                .accessibilityIdentifier("days.summary.more")
            }
        }
    }

    @ViewBuilder private func content(_ row: DaysSummaryPlan.Row) -> some View {
        switch row {
        case .updating:
            // No figures while an area deletion the hub has not confirmed may still be counted in them.
            LabeledContent("This month, this year and records", value: DaysText.updating)
        case .thisMonth: period("This month", summary.thisMonth)
        case .thisYear: period("This year", summary.thisYear)
        case .longest:
            record(
                "Longest day", symbol: "ruler", value: summary.longest.map { DaysText.distance($0.distanceMetres) },
                spoken: summary.longest.map { DaysText.spokenDistance($0.distanceMetres) }, date: summary.longest?.date)
        case .fastest:
            record(
                "Fastest", symbol: "gauge.with.dots.needle.67percent",
                value: summary.fastest.map { DaysText.speed($0.maxSpeed) },
                spoken: summary.fastest.map { DaysText.spokenSpeed($0.maxSpeed) }, date: summary.fastest?.date)
        case .streak:
            record(
                "Most days in a row", symbol: "flame", value: summary.streak.map { DaysText.dayCount($0.length) },
                spoken: summary.streak.map { DaysText.dayCount($0.length) }, date: nil)
        }
    }

    private func period(_ title: String, _ period: DaysSummary.Period) -> some View {
        let parts = FigureText.split(DaysText.distance(period.metres))
        return LabeledContent {
            VStack(alignment: .trailing, spacing: MagraSpace.stack) {
                MagraValueText(value: parts.value, unit: parts.unit, font: MagraType.bodyEmphasized)
                Text(DaysText.dayCount(period.days)).font(MagraType.caption).foregroundStyle(MagraColor.text2)
            }
        } label: {
            Label(title, systemImage: "calendar")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(DaysText.spokenDistance(period.metres)), \(DaysText.dayCount(period.days))")
    }

    private func record(_ title: String, symbol: String, value: String?, spoken: String?, date: LocalDay?) -> some View {
        LabeledContent {
            Text(value ?? "Unavailable").monospacedDigit().foregroundStyle(MagraColor.text)
        } label: {
            Label {
                Text(title)
                if let date { Text(DaysText.shortDate(date)) }
            } icon: {
                Image(systemName: symbol)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([spoken ?? "Not available", date.map(DaysText.fullDate)].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Loading, empty or unavailable: the system's spinner or unavailable content, keeping the identifiers.
struct DaysMessage: View {
    let identifier: String
    let symbol: String?
    let title: String
    let detail: String?
    let retry: (() -> Void)?
    var openHub: (() -> Void)?

    var body: some View {
        Group {
            if let symbol {
                ContentUnavailableView {
                    Label(title, systemImage: symbol)
                } description: {
                    if let detail { Text(detail) } else if retry != nil { Text("Days could not be loaded.") }
                } actions: {
                    if let retry {
                        Button("Try Again", action: retry).trackexSecondaryAction()
                    }
                    if let openHub { DaysOpenHubButton(action: openHub) }
                }
            } else {
                ProgressView(title)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// Offered where only pairing again brings the hub's days back.
struct DaysOpenHubButton: View {
    let action: () -> Void

    var body: some View {
        Button("Open Settings > Hub", action: action)
            .trackexSecondaryAction()
            .accessibilityIdentifier("days.openHub")
    }
}

/// Above the summary while the rows come from the saved copy: the cause and when it was last fetched.
struct DaysSavedNotice: View {
    let cause: HistoryCacheCause?
    let offline: Bool
    let fetchedAt: Date?
    let empty: Bool
    var openHub: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            Label {
                VStack(alignment: .leading, spacing: MagraSpace.stack) {
                    Text(empty ? "No saved days" : "Showing saved days")
                        .font(MagraType.bodyEmphasized)
                        .foregroundStyle(MagraColor.text)
                    Text(causeText)
                        .font(MagraType.caption)
                        .foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: DaysStateText.savedSymbol(cause, offline: offline))
                    .foregroundStyle(MagraColor.warning)
            }
            .accessibilityElement(children: .combine)
            if DaysStateText.needsPairing(cause), let openHub { DaysOpenHubButton(action: openHub) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("days.saved")
    }

    private var causeText: String {
        let reason = DaysStateText.savedReason(cause, offline: offline)
        guard let fetchedAt else { return reason }
        return "\(reason) \u{00B7} saved \(fetchedAt.formatted(date: .abbreviated, time: .shortened))"
    }
}
