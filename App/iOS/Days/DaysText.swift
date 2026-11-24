import Foundation
import TrackexCore
import TrackexUI

/// Days' words and numbers in the chosen distance units: shown text and the full spoken form.
enum DaysText {
    static func date(_ day: LocalDay) -> Date? {
        Calendar.current.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    }

    /// "Tuesday 24 November".
    static func rowDate(_ day: LocalDay) -> String {
        date(day)?.formatted(.dateTime.weekday(.wide).day().month(.wide)) ?? day.description
    }

    /// "Tuesday 24 November 2026".
    static func fullDate(_ day: LocalDay) -> String {
        date(day)?.formatted(.dateTime.weekday(.wide).day().month(.wide).year()) ?? day.description
    }

    /// "24 Nov 2026".
    static func shortDate(_ day: LocalDay) -> String {
        date(day)?.formatted(.dateTime.day().month(.abbreviated).year()) ?? day.description
    }

    /// "November 2026".
    static func month(_ group: DaysMonth) -> String {
        let components = DateComponents(year: group.year, month: group.month, day: 1, hour: 12)
        return Calendar.current.date(from: components)?.formatted(.dateTime.month(.wide).year()) ?? group.id
    }

    static func distance(_ metres: Double, units: DistanceUnits = .current) -> String {
        let miles = units.usesMiles()
        let value = metres / (miles ? 1609.344 : 1000)
        return "\(value.formatted(.number.precision(.fractionLength(1)))) \(miles ? "mi" : "km")"
    }

    static func spokenDistance(_ metres: Double, units: DistanceUnits = .current) -> String {
        let miles = units.usesMiles()
        let value = metres / (miles ? 1609.344 : 1000)
        return "\(value.formatted(.number.precision(.fractionLength(1)))) \(miles ? "miles" : "kilometres")"
    }

    static func duration(_ seconds: Int) -> String {
        let minutes = max(0, seconds) / 60
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func spokenDuration(_ seconds: Int) -> String {
        let minutes = max(0, seconds) / 60
        let hours = minutes / 60, rest = minutes % 60
        let hourText = hours == 1 ? "1 hour" : "\(hours) hours"
        let minuteText = rest == 1 ? "1 minute" : "\(rest) minutes"
        if hours == 0 { return minuteText }
        return rest == 0 ? hourText : "\(hourText) \(minuteText)"
    }

    /// "38 km/h", or a dash when no speed is known.
    static func speed(_ metresPerSecond: Double?, units: DistanceUnits = .current) -> String {
        guard let metresPerSecond, metresPerSecond >= 0 else { return "-" }
        let miles = units.usesMiles()
        let value = metresPerSecond * 3.6 / (miles ? 1.609344 : 1)
        return "\(Int(value.rounded())) \(miles ? "mph" : "km/h")"
    }

    static func spokenSpeed(_ metresPerSecond: Double?, units: DistanceUnits = .current) -> String {
        guard let metresPerSecond, metresPerSecond >= 0 else { return "Not available" }
        let miles = units.usesMiles()
        let value = metresPerSecond * 3.6 / (miles ? 1.609344 : 1)
        return "\(Int(value.rounded())) \(miles ? "miles per hour" : "kilometres per hour")"
    }

    static func dayCount(_ count: Int) -> String { count == 1 ? "1 day" : "\(count) days" }

    /// The row's one spoken label.
    /// In place of figures that may still count points of an area deletion the hub has not confirmed.
    static let updating = "Updating"

    static func rowLabel(_ day: DaySummary) -> String {
        if day.figuresPending { return "\(fullDate(day.date)), \(updating)" }
        return "\(fullDate(day.date)), distance \(spokenDistance(day.distanceMetres)), "
            + "duration \(spokenDuration(day.durationSeconds)), maximum speed \(spokenSpeed(day.maxSpeed))"
    }
}
