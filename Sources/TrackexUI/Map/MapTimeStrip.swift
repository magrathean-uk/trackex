#if os(iOS) || os(macOS)
import SwiftUI
import TrackexCore

/// The time strip that drops from the period pill. Row 1: all time and one chip per year with
/// history; a chosen year adds its twelve months; a chosen month adds its calendar. Bars and dots
/// scale with the distance from the days list. Every choice applies at once from the loaded tracks.
/// Swiping up or VoiceOver's escape closes it; a tap on the map closes it through `MapModel.open(at:toleranceMetres:)`.
public extension MapModel {
    /// VoiceOver's escape (two-finger scrub) on the open strip: closes it and asks the bar to return
    /// VoiceOver focus to the period button, so the owner does not have to find it again.
    func escapeStrip() {
        guard isStripOpen else { return }
        isStripOpen = false
        periodFocusRequest += 1
    }
}

struct MapTimeStrip: View {
    @Bindable var model: MapModel

    var body: some View {
        VStack(alignment: .leading, spacing: TTSpace.m) {
            yearRow
            if let year = selectedYear {
                monthRow(year)
            }
            if let year = selectedYear, let month = selectedMonth {
                MapStripCalendar(model: model, year: year, month: month)
            }
        }
        .font(TTType.stripLabel)
        .padding(TTSpace.m)
        .frame(maxWidth: .infinity)
        .ttFloatingSurface(RoundedRectangle(cornerRadius: TTRadius.floating, style: .continuous))
        .gesture(DragGesture(minimumDistance: TTSpace.l).onEnded { value in
            if value.translation.height < 0 { model.isStripOpen = false }
        })
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { model.escapeStrip() }
        .accessibilityIdentifier("map.strip")
    }

    /// The year shown in row 2: the anchor's year once a year, month or day is chosen.
    private var selectedYear: Int? {
        model.filter.period == .allTime ? nil : model.filter.anchor?.year
    }

    /// The month shown as a calendar: the anchor's month once a month or day is chosen.
    private var selectedMonth: Int? {
        switch model.filter.period {
        case .month, .day: model.filter.anchor?.month
        case .allTime, .year: nil
        }
    }

    private var yearRow: some View {
        let years = model.years
        let longest = years.map { model.distances.year($0) }.max() ?? 0
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: TTSpace.xs + TTSpace.xs / 2) {
                MapStripChip(title: "All time", bar: nil, selected: model.filter.period == .allTime, enabled: true) {
                    model.chooseAllTime()
                }
                .accessibilityLabel("All time")
                .accessibilityIdentifier("map.strip.all")
                ForEach(years, id: \.self) { year in
                    MapStripChip(
                        title: String(year), bar: Self.fraction(model.distances.year(year), of: longest),
                        selected: selectedYear == year, enabled: true
                    ) { model.choose(year: year) }
                    .accessibilityIdentifier("map.strip.year.\(year)")
                }
            }
        }
        // Chips that fit start at the left; a row that overflows opens at its latest year.
        .defaultScrollAnchor(.leading, for: .alignment)
        .defaultScrollAnchor(.trailing, for: .initialOffset)
    }

    private func monthRow(_ year: Int) -> some View {
        let longest = model.distances.longestMonth(of: year)
        let symbols = Self.monthSymbols()
        return HStack(alignment: .bottom, spacing: TTSpace.xs / 2) {
            ForEach(1...12, id: \.self) { month in
                let hasData = model.hasData(year: year, month: month)
                MapStripChip(
                    title: symbols[month - 1], bar: hasData ? Self.fraction(model.distances.month(month, of: year), of: longest) : nil,
                    selected: selectedMonth == month, enabled: hasData, compact: true
                ) { model.choose(month: month) }
                .accessibilityLabel(Self.monthName(month))
                .accessibilityIdentifier("map.strip.month.\(month)")
            }
        }
    }

    /// A distance as a share of the row's longest, 0 to 1; 0 when the row has no distance yet.
    static func fraction(_ distance: Double, of longest: Double) -> Double {
        guard longest > 0 else { return 0 }
        return min(max(distance / longest, 0), 1)
    }

    /// One-letter month labels of the current locale, January first.
    static func monthSymbols(locale: Locale = .autoupdatingCurrent) -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar.veryShortStandaloneMonthSymbols
    }

    static func monthName(_ month: Int, locale: Locale = .autoupdatingCurrent) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        return calendar.standaloneMonthSymbols[month - 1]
    }
}

/// A strip chip: a label under a bar whose height is the distance share, or a text-only chip.
struct MapStripChip: View {
    let title: String
    /// Nil for a chip without a bar ("All", months without history).
    let bar: Double?
    let selected: Bool
    let enabled: Bool
    var compact = false
    let action: () -> Void

    private static let barWidth: CGFloat = 14
    private static let compactBarWidth: CGFloat = 10
    private static let minimumBar: CGFloat = 2
    private static let chipMinWidth: CGFloat = 38
    private static let barOpacity: Double = 0.55

    var body: some View {
        Button(action: action) {
            VStack(spacing: TTSpace.xs) {
                ZStack(alignment: .bottom) {
                    Color.clear
                    if let bar {
                        RoundedRectangle(cornerRadius: TTSpace.xs / 2)
                            .fill(selected ? Color.trackexAccent : Color.trackexAccent.opacity(Self.barOpacity))
                            .frame(width: compact ? Self.compactBarWidth : Self.barWidth,
                                   height: max(Self.minimumBar, TTLayout.stripBarMaxHeight * bar))
                    }
                }
                .frame(height: TTLayout.stripBarMaxHeight)
                Text(title)
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.trackexAccent : (enabled ? Color.textSecondary : Color.textTertiary))
            .padding(.horizontal, compact ? 0 : TTSpace.xs + TTSpace.xs / 2)
            .padding(.vertical, TTSpace.xs + TTSpace.xs / 2)
            .frame(minWidth: compact ? 0 : Self.chipMinWidth, maxWidth: compact ? .infinity : nil)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: TTRadius.card)
                        .fill(Color.trackexAccent.opacity(TTOpacity.tint))
                }
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: TTRadius.card).strokeBorder(Color.trackexAccent, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The calendar row of the strip: weekday initials, then one cell per day with a dot whose opacity
/// is that day's share of the month's longest day. Days without history are tertiary and disabled.
struct MapStripCalendar: View {
    @Bindable var model: MapModel
    let year: Int
    let month: Int

    private static let dot: CGFloat = 5
    private static let cellHeight: CGFloat = 34
    /// The faintest dot of a day with history, so a short day still shows.
    private static let minimumDot: Double = 0.25

    var body: some View {
        let calendar = Calendar.autoupdatingCurrent
        let blanks = Self.leadingBlanks(year: year, month: month, firstWeekday: calendar.firstWeekday)
        let days = Self.days(year: year, month: month)
        let longest = model.distances.longestDay(in: month, of: year)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)
        LazyVGrid(columns: columns, spacing: TTSpace.xs) {
            // Distinct ids across the three groups, so the lazy grid never sees one twice.
            ForEach(Array(Self.weekdayInitials(calendar).enumerated()), id: \.offset) { _, initial in
                Text(initial).foregroundStyle(Color.textTertiary).accessibilityHidden(true)
            }
            ForEach((0..<blanks).map { "blank\($0)" }, id: \.self) { _ in Color.clear.frame(height: Self.cellHeight) }
            ForEach(days, id: \.self) { day in
                cell(day, longest: longest)
            }
        }
    }

    private func cell(_ day: LocalDay, longest: Double) -> some View {
        let hasData = model.hasData(day)
        let selected = model.filter.period == .day && model.filter.anchor == day
        let share = MapTimeStrip.fraction(model.distances.day(day), of: longest)
        // A day whose distance has not been read (the days list is still loading, or failed) is spoken
        // without one, not as zero.
        let spokenMetres = hasData ? model.distances.byDay[day] : nil
        return Button { model.choose(day: day) } label: {
            VStack(spacing: TTSpace.xs - 1) {
                Text(String(day.day))
                Circle()
                    .fill(Color.trackexAccent)
                    .frame(width: Self.dot, height: Self.dot)
                    .opacity(hasData ? max(Self.minimumDot, share) : 0)
            }
            .foregroundStyle(selected ? Color.trackexAccent : (hasData ? Color.textPrimary : Color.textTertiary))
            .frame(maxWidth: .infinity, minHeight: Self.cellHeight)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: TTRadius.card).fill(Color.trackexAccent.opacity(TTOpacity.tint))
                }
            }
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: TTRadius.card).strokeBorder(Color.trackexAccent, lineWidth: 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasData)
        .accessibilityLabel(Self.spokenLabel(day, metres: spokenMetres))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("map.strip.day.\(day)")
    }

    /// What VoiceOver reads for a cell: "Tuesday 11 November, 7.7 miles" (kilometres in a metric
    /// locale, as on the day screen), or just the date for a day without history or without a distance.
    static func spokenLabel(_ day: LocalDay, metres: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        let title = spokenDay(day)
        guard let metres else { return title }
        return "\(title), \(DayFormat.distanceSpoken(metres, locale: locale))"
    }

    private static let spokenCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static let spokenStyle = Date.VerbatimFormatStyle(
        format: "\(weekday: .wide) \(day: .defaultDigits) \(month: .wide)",
        locale: Locale(identifier: "en_GB"), timeZone: .gmt, calendar: spokenCalendar)

    /// "Tuesday 11 November": the cell's month and year are already announced by the strip.
    static func spokenDay(_ day: LocalDay) -> String {
        let date = spokenCalendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
        return (date ?? .distantPast).formatted(spokenStyle)
    }

    /// Every day of the month.
    static func days(year: Int, month: Int) -> [LocalDay] {
        (1...31).compactMap { LocalDay(year: year, month: month, day: $0) }
    }

    /// Empty cells before the 1st, for a week that starts on `firstWeekday` (1 Sunday ... 7 Saturday).
    static func leadingBlanks(year: Int, month: Int, firstWeekday: Int) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1, hour: 12)) else {
            return 0
        }
        let weekday = calendar.component(.weekday, from: first)
        return (weekday - firstWeekday + 7) % 7
    }

    /// One-letter weekday headers in the calendar's week order.
    static func weekdayInitials(_ calendar: Calendar) -> [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let start = calendar.firstWeekday - 1
        return Array(symbols[start...] + symbols[..<start])
    }
}
#endif
