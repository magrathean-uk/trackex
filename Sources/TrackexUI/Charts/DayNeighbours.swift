import TrackexCore

/// The days either side of one day, among the days that have history.
public enum DayNeighbours {
    public static func around(_ day: LocalDay, in days: [LocalDay]) -> (previous: LocalDay?, next: LocalDay?) {
        (days.filter { $0 < day }.max(), days.filter { $0 > day }.min())
    }
}
