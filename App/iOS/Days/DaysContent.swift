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
            LazyVStack(alignment: .leading, spacing: TTSpace.l) {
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
            .padding(.horizontal, TTSpace.l)
            .padding(.bottom, TTSpace.xl)
        }
        .background(Color.surfaceBase)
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
                VStack(alignment: .leading, spacing: TTSpace.s) {
                    Text(DaysText.month(month))
                        .font(TTType.cardTitle)
                        .foregroundStyle(Color.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                    // Lazy, so a long month builds only the rows on screen; thumbnails come prebuilt.
                    LazyVStack(spacing: 0) {
                        ForEach(Array(month.days.enumerated()), id: \.element.date) { index, day in
                            if index > 0 { DaysDivider(inset: textRows ? TTSpace.l : nil) }
                            if textRows {
                                ChooseDayRow(day: day) { open(day.date) }
                            } else {
                                DayRow(day: day, fragments: days.thumbnails[day.date] ?? []) { open(day.date) }
                            }
                        }
                    }
                    .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
                }
            }
        }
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
            HStack(spacing: TTSpace.m) {
                if !dynamicTypeSize.isAccessibilitySize {
                    DayThumbnail(fragments: fragments)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(DaysText.rowDate(day.date))
                        .font(TTType.cardTitle)
                        .foregroundStyle(Color.textPrimary)
                    if day.figuresPending {
                        reading(DaysText.updating)
                    } else if dynamicTypeSize.isAccessibilitySize {
                        reading("Distance \(DaysText.distance(day.distanceMetres))")
                        reading("Duration \(DaysText.duration(day.durationSeconds))")
                        reading("Max \(DaysText.speed(day.maxSpeed))")
                    } else {
                        reading(
                            "\(DaysText.distance(day.distanceMetres)) \u{00B7} \(DaysText.duration(day.durationSeconds))"
                                + " \u{00B7} Max \(DaysText.speed(day.maxSpeed))")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(TTType.caption)
                    .foregroundStyle(Color.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, TTSpace.m)
            .padding(.vertical, TTSpace.s)
            .frame(minHeight: TTLayout.minimumTapTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(DaysText.rowLabel(day))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("days.row")
    }

    private func reading(_ text: String) -> some View {
        Text(text)
            .font(TTType.caption)
            .foregroundStyle(Color.textSecondary)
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
            VStack(alignment: .leading, spacing: TTSpace.s) {
                Text("This month, this year and records").font(TTType.caption).foregroundStyle(Color.textSecondary)
                Text(DaysText.updating).font(TTType.metricValue).foregroundStyle(Color.textPrimary)
            }
            .padding(TTSpace.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("days.summary")
        } else {
            figures
        }
    }

    private var figures: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            if dynamicTypeSize.isAccessibilitySize {
                period("This month", summary.thisMonth)
                period("This year", summary.thisYear)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: TTSpace.l) {
                        period("This month", summary.thisMonth).frame(maxWidth: .infinity, alignment: .leading)
                        period("This year", summary.thisYear).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: TTSpace.m) {
                        period("This month", summary.thisMonth)
                        period("This year", summary.thisYear)
                    }
                }
            }
            Rectangle().fill(Color.hairline).frame(height: 0.5)
            Text("Records")
                .font(TTType.cardTitle)
                .foregroundStyle(Color.textPrimary)
                .accessibilityAddTraits(.isHeader)
            record(
                "Longest day", value: summary.longest.map { DaysText.distance($0.distanceMetres) },
                spoken: summary.longest.map { DaysText.spokenDistance($0.distanceMetres) }, date: summary.longest?.date)
            record(
                "Fastest", value: summary.fastest.map { DaysText.speed($0.maxSpeed) },
                spoken: summary.fastest.map { DaysText.spokenSpeed($0.maxSpeed) }, date: summary.fastest?.date)
            record(
                "Most days in a row", value: summary.streak.map { DaysText.dayCount($0.length) },
                spoken: summary.streak.map { DaysText.dayCount($0.length) }, date: nil)
        }
        .padding(TTSpace.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("days.summary")
    }

    private func period(_ title: String, _ period: DaysSummary.Period) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(TTType.caption).foregroundStyle(Color.textSecondary)
            Text(DaysText.distance(period.metres)).font(TTType.metricValue).foregroundStyle(Color.textPrimary)
            Text(DaysText.dayCount(period.days)).font(TTType.caption).foregroundStyle(Color.textSecondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(DaysText.spokenDistance(period.metres)), \(DaysText.dayCount(period.days))")
    }

    private func record(_ title: String, value: String?, spoken: String?, date: LocalDay?) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                    recordValue(value, date: date)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: TTSpace.s) {
                        Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                        Spacer(minLength: TTSpace.s)
                        recordValue(value, date: date)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(TTType.rowTitle).foregroundStyle(Color.textPrimary)
                        recordValue(value, date: date)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([spoken ?? "Not available", date.map(DaysText.fullDate)].compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder private func recordValue(_ value: String?, date: LocalDay?) -> some View {
        let valueText = Text(value ?? "-").font(TTType.rowTitle.monospacedDigit()).foregroundStyle(Color.textPrimary)
        let dateText = date.map { Text(DaysText.shortDate($0)).font(TTType.caption).foregroundStyle(Color.textSecondary) }
        if dynamicTypeSize.isAccessibilitySize {
            // At accessibility sizes the value and its date take a line each.
            VStack(alignment: .leading, spacing: 2) {
                valueText
                dateText
            }
        } else {
            HStack(spacing: TTSpace.s) {
                valueText
                dateText
            }
        }
    }
}

/// Loading, empty or unavailable: symbol, title, explanation and, when it helps, Try again.
struct DaysMessage: View {
    let identifier: String
    let symbol: String?
    let title: String
    let detail: String?
    let retry: (() -> Void)?

    var body: some View {
        VStack(spacing: TTSpace.m) {
            if let symbol {
                Image(systemName: symbol).font(TTType.heroSymbol).foregroundStyle(Color.textSecondary)
                    .accessibilityHidden(true)
            } else {
                ProgressView()
            }
            Text(title).font(TTType.cardTitle).foregroundStyle(Color.textPrimary)
            if let detail {
                Text(detail).font(TTType.footnote).foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let retry {
                Button("Try again", action: retry)
                    .buttonStyle(CapsuleButtonStyle(kind: .control, height: TTLayout.minimumTapTarget))
                    .accessibilityIdentifier("days.retry")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, TTSpace.xl * 2)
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
        VStack(alignment: .leading, spacing: TTSpace.s) {
            HStack(alignment: .top, spacing: TTSpace.m) {
                Image(systemName: DaysStateText.savedSymbol(cause, offline: offline))
                    .foregroundStyle(Color.statusPending)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(empty ? "No saved days" : "Showing saved days")
                        .font(TTType.rowTitle)
                        .foregroundStyle(Color.textPrimary)
                    Text(causeText)
                        .font(TTType.footnote)
                        .foregroundStyle(Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            if DaysStateText.needsPairing(cause), let openHub {
                Button("Open Settings > Hub", action: openHub)
                    .font(TTType.rowTitle)
                    .foregroundStyle(Color.trackexAccent)
                    .frame(minHeight: TTLayout.minimumTapTarget)
                    .accessibilityIdentifier("days.openHub")
            }
        }
        .padding(TTSpace.m)
        .background(Color.surfaceRaised, in: RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("days.saved")
    }

    private var causeText: String {
        let reason = DaysStateText.savedReason(cause, offline: offline)
        guard let fetchedAt else { return reason }
        return "\(reason) \u{00B7} saved \(fetchedAt.formatted(date: .abbreviated, time: .shortened))"
    }
}

struct DaysDivider: View {
    /// The leading inset; nil lines up with the text after a Days row's thumbnail.
    var inset: CGFloat?

    var body: some View {
        Rectangle().fill(Color.hairline).frame(height: 0.5)
            .padding(.leading, inset ?? TTSpace.m + TTLayout.dayThumbnail + TTSpace.m)
    }
}
