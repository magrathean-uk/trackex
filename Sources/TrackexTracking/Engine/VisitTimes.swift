import Foundation
import TrackexCore

/// The times Core Location reports for a visit, kept free of Core Location so the host tests cover them.
enum VisitTimes {
    /// An arrival further back than this is no real visit report: visits come minutes to hours late, and a stay of
    /// days reports the day it began.
    static let maximumArrivalAge: TimeInterval = 7 * 86_400

    /// The event a visit stands for and its time. A visit still open has a departure in the distant future. An
    /// arrival Core Location does not know is the distant past: the phone is there now, so it counts from `now`.
    static func event(arrival: Date, departure: Date, now: Date) -> (kind: PointEvent, time: Date) {
        guard departure == .distantFuture else { return (.left, departure) }
        return (.arrived, arrival == .distantPast ? now : arrival)
    }

    /// Whether an arrival can open a stay: none older than `lastOutput`, the last point or marker made, or, before
    /// there is one, older than `maximumArrivalAge`.
    static func isPlausibleArrival(_ time: Date, after lastOutput: Date?, now: Date) -> Bool {
        // Compared as stored, to the millisecond: an arrival within the last output's millisecond is not older.
        if let lastOutput { return time.epochMilliseconds >= lastOutput.epochMilliseconds }
        return now.timeIntervalSince(time) <= maximumArrivalAge
    }
}
