import SwiftUI
import TrackexCore
import TrackexUI

/// The scrolling Days column (`days.list`): the data state, the optional summary, then the month groups.
struct DaysContent: View {
    let days: DaysModel
    let showSummary: Bool
    /// Points still on the phone, for the empty state's wording.
    let pendingPoints: Int
    /// The Settings chooser's text rows (date and distance) instead of Days rows with thumbnails.
    var textRows = false
    let open: (LocalDay) -> Void
    /// Opens Settings > Hub, from the saved notice when pairing is needed.
    var openHub: (() -> Void)?
    /// A retry or refresh asked for; the next finished read is announced once.
    @State private var announceNext = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
                switch days.phase {
                case .loading:
                    DaysMessage(identifier: "days.loading", symbol: nil, title: "Loading days", detail: nil, retry: nil)
                case .failed:
                    let message = DaysStateText.unavailable(offline: days.offline, recoveryHeld: days.recoveryHeld)
                    DaysMessage(
                        identifier: "days.unavailable", symbol: message.symbol, title: message.title,
                        detail: message.detail, retry: { retry() })
                case .ready:
                    ready
                }
            }
            .magraTabPage()
        }
        .background(MagraColor.ground)
        .refreshable {
            announceNext = true
            await days.load()
            HistoryChanges.post(sender: days)
        }
        .accessibilityAction(named: "Refresh") { retry() }
        .onChange(of: days.revision) {
            guard announceNext else { return }
            announceNext = false
            let message = DaysStateText.unavailable(offline: days.offline, recoveryHeld: days.recoveryHeld)
            let text = days.phase == .failed ? message.title : "Days updated"
            AccessibilityNotification.Announcement(text).post()
        }
        .accessibilityIdentifier("days.list")
    }

    private func retry() {
        announceNext = true
        Task { await days.load() }
        HistoryChanges.post(sender: days)
    }

    @ViewBuilder private var ready: some View {
        if days.isSaved {
            DaysSavedNotice(
                cause: days.cacheCause ?? .unreachable, offline: days.offline, fetchedAt: days.fetchedAt,
                empty: days.days.isEmpty, openHub: openHub)
        }
        if days.days.isEmpty {
            if !days.isSaved {
                DaysMessage(
                    identifier: "days.empty", symbol: "calendar", title: "No days yet",
                    detail: pendingPoints > 0 ? "Your first points are waiting to upload." : "Recorded days will appear here.",
                    retry: nil)
            }
        } else {
            if showSummary { DaysSummaryCard(summary: days.summary()) }
            ForEach(days.months) { month in
                MagraSection(DaysText.month(month)) { monthRows(month) }
            }
        }
    }

    /// Lazy, so a long month builds only the rows on screen; thumbnails come prebuilt.
    private func monthRows(_ month: DaysMonth) -> some View {
        MagraCard(padding: 0) {
            LazyVStack(spacing: 0) {
                ForEach(Array(month.days.enumerated()), id: \.element.date) { index, day in
                    if index > 0 { DaysDivider() }
                    if textRows {
                        ChooseDayRow(day: day) { open(day.date) }
                    } else {
                        DayRow(day: day, fragments: days.thumbnails[day.date] ?? []) { open(day.date) }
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

/// One date: thumbnail, date, distance, duration and Max speed, and a disclosure. Read as one button.
struct DayRow: View {
    let day: DaySummary
    /// The day's clipped route; empty leaves the tile blank (no geometry, or a clip source unreadable).
    let fragments: [ThumbnailFragment]
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: MagraSpace.m) {
                if !dynamicTypeSize.isAccessibilitySize {
                    DayThumbnail(fragments: fragments)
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
                Image(magra: .chevronRight)
                    .font(MagraType.label)
                    .foregroundStyle(MagraColor.text3)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, MagraSpace.s)
            .frame(minHeight: MagraLayout.rowMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(MagraPlainButtonStyle(bleed: MagraSpace.cardPadding))
        .padding(.horizontal, MagraSpace.cardPadding)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DaysText.rowLabel(day))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("days.row")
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

/// This month, this year and the three records (`days.summary`), read-only.
struct DaysSummaryCard: View {
    let summary: DaysSummary
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if summary.updating {
            // No figures while an area deletion the hub has not confirmed may still be counted in them.
            MagraCard {
                VStack(alignment: .leading, spacing: MagraSpace.s) {
                    Text("This month, this year and records").font(MagraType.caption).foregroundStyle(MagraColor.text2)
                    Text(DaysText.updating).font(MagraType.metricValue).foregroundStyle(MagraColor.text)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("days.summary")
        } else {
            figures
        }
    }

    private var figures: some View {
        VStack(alignment: .leading, spacing: MagraSpace.sectionSpacing) {
            MagraMetricGrid {
                period("This month", summary.thisMonth)
                period("This year", summary.thisYear)
            }
            MagraSection("Records") { records }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("days.summary")
    }

    private var records: some View {
        MagraCard(padding: 0) {
            VStack(spacing: 0) {
                record(
                    "Longest day", value: summary.longest.map { DaysText.distance($0.distanceMetres) },
                    spoken: summary.longest.map { DaysText.spokenDistance($0.distanceMetres) }, date: summary.longest?.date)
                DaysDivider()
                record(
                    "Fastest", value: summary.fastest.map { DaysText.speed($0.maxSpeed) },
                    spoken: summary.fastest.map { DaysText.spokenSpeed($0.maxSpeed) }, date: summary.fastest?.date)
                DaysDivider()
                record(
                    "Most days in a row", value: summary.streak.map { DaysText.dayCount($0.length) },
                    spoken: summary.streak.map { DaysText.dayCount($0.length) }, date: nil)
            }
        }
    }

    private func period(_ title: String, _ period: DaysSummary.Period) -> some View {
        let parts = FigureText.split(DaysText.distance(period.metres))
        return MagraMetricTile(
            title, icon: .calendar, value: parts.value, unit: parts.unit, note: DaysText.dayCount(period.days))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue("\(DaysText.spokenDistance(period.metres)), \(DaysText.dayCount(period.days))")
    }

    private func record(_ title: String, value: String?, spoken: String?, date: LocalDay?) -> some View {
        MagraRow(
            title, subtitle: date.map { DaysText.shortDate($0) }, value: value ?? "Unavailable")
            .padding(.horizontal, MagraSpace.cardPadding)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue([spoken ?? "Not available", date.map(DaysText.fullDate)].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Loading, empty or unavailable: the kit's skeleton, empty card or error card, keeping the identifiers.
struct DaysMessage: View {
    let identifier: String
    let symbol: String?
    let title: String
    let detail: String?
    let retry: (() -> Void)?

    var body: some View {
        Group {
            if symbol == nil {
                MagraLoadingSwap(isLoading: true, height: 96) { EmptyView() }
            } else if let retry {
                MagraErrorState(title, message: detail ?? "Days could not be loaded.", retry: retry)
            } else {
                MagraEmptyState(title, message: detail ?? "", icon: .calendar)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// Above the summary while the rows come from the saved copy: the cause and when it was last fetched.
struct DaysSavedNotice: View {
    let cause: HistoryCacheCause
    let offline: Bool
    let fetchedAt: Date?
    let empty: Bool
    var openHub: (() -> Void)?

    var body: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                HStack(alignment: .top, spacing: MagraSpace.m) {
                    Image(systemName: DaysStateText.savedSymbol(cause, offline: offline))
                        .foregroundStyle(MagraColor.warning)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: MagraSpace.stack) {
                        Text(empty ? "No saved days" : "Showing saved days")
                            .font(MagraType.bodyEmphasized)
                            .foregroundStyle(MagraColor.text)
                        Text(causeText)
                            .font(MagraType.caption)
                            .foregroundStyle(MagraColor.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                if DaysStateText.needsPairing(cause), let openHub {
                    Button("Open Settings > Hub", action: openHub)
                        .buttonStyle(MagraSecondaryButtonStyle())
                        .accessibilityIdentifier("days.openHub")
                }
            }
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

/// A full-width hairline between rows inside a card.
struct DaysDivider: View {
    var body: some View {
        Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth)
    }
}
