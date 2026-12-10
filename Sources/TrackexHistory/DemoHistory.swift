import Foundation
import Synchronization
import TrackexCore

/// Whether sample data (item 12G) is on, read by every switched seam at call time, from any thread. The shell's
/// `DemoMode` persists it and sets it; nothing here touches the store, the Keychain or the network.
public final class SampleDataSwitch: Sendable {
    private let state: Mutex<(isOn: Bool, generation: UInt64)>

    public init(isOn: Bool = false) { state = Mutex((isOn, 0)) }

    public var isOn: Bool { state.withLock { $0.isOn } }

    /// The value with how many times it changed, so a read begun before a change can tell it is stale.
    public var current: (isOn: Bool, generation: UInt64) { state.withLock { $0 } }

    public func set(_ isOn: Bool) {
        state.withLock { value in
            guard value.isOn != isOn else { return }
            value = (isOn, value.generation &+ 1)
        }
    }
}

/// What a write gets while sample data is on: nothing reaches the store, the outbox or the hub.
public enum SampleDataError: Error, Sendable, Equatable {
    case sampleDataActive
}

/// A fictional history for App Review and "Try with sample data": two weeks of days ending yesterday around
/// downtown San Jose, a routine of walks, a run, a bike commute, town drives and a trip out on I-280. The trips
/// follow real streets and paths through public places: baked from OpenStreetMap (`DemoRoutes.swift`) and, once
/// the app has routed them with Apple Maps, along those lines instead (`DemoRouteBook`). They cover all five speed
/// bands (7, 15, 35 and 90 km/h boundaries). Held in memory only; nothing is stored or sent.
public struct DemoHistory: HistoryReading {
    /// The town's centre. Every sample point lies within `maximumReachMetres` of it.
    public static let centre = Coordinate(latitude: 37.3300, longitude: -121.8900)
    public static let maximumReachMetres = 20_000.0
    public static let dayCount = 14

    /// One kind of trip: its route, its speed in metres per second and when it starts, in local hours.
    struct Leg: Sendable {
        let route: DemoRoute
        let speed: Double
        let startHour: Double
    }

    static let legs: [Leg] = [
        Leg(route: .roseGardenWalk, speed: 1.4, startHour: 7.5),
        Leg(route: .downtownWalk, speed: 1.3, startHour: 12.25),
        Leg(route: .riverRun, speed: 3.0, startHour: 6.5),
        Leg(route: .commuteIn, speed: 5.5, startHour: 8.5),
        Leg(route: .commuteHome, speed: 5.2, startHour: 17.5),
        Leg(route: .creekRide, speed: 5.0, startHour: 9.0),
        Leg(route: .santanaRowDrive, speed: 12.0, startHour: 18.75),
        Leg(route: .eastsideDrive, speed: 11.5, startHour: 19.5),
        Leg(route: .cupertinoDrive, speed: 26.5, startHour: 10.5)
    ]

    /// Which legs each day uses, by day index: a bike commute on most days, a run, walks and drives around it, and
    /// two days out (5 and 13). Day 12 is the walk, run and bike day the screenshots open.
    static func legIndices(day index: Int) -> [Int] {
        [
            [2, 3, 4], [0, 3, 1, 4], [3, 4, 6], [2, 3, 1, 4], [3, 4, 7], [0, 8], [5, 6], [2, 3, 4], [3, 1, 4, 6],
            [0, 3, 4], [3, 4, 7], [2, 3, 1, 4], [0, 2, 5], [8, 1]
        ][index % dayCount]
    }

    public let days: [LocalDay]
    private let utcOffsetMinutes: Int
    private let routes: DemoRouteBook
    private let built = BuiltPoints()
    private let clock: @Sendable () -> Date

    /// `today` is excluded: the sample ends yesterday. `utcOffsetMinutes` places the trips at local hours. `routes`
    /// holds the lines the trips follow; the app resolves it with Apple Maps while sample data is on.
    public init(
        today: LocalDay, utcOffsetMinutes: Int = 0, routes: DemoRouteBook = DemoRouteBook(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.clock = clock
        self.utcOffsetMinutes = utcOffsetMinutes
        self.routes = routes
        days = stride(from: Self.dayCount, through: 1, by: -1).compactMap { Self.day(today, minus: $0) }
    }

    /// Every day's points, built again only after the route book swapped a line.
    private var points: [LocalDay: [Point]] {
        let lines = routes.lines()
        if let points = built.points(for: lines.generation) { return points }
        var points: [LocalDay: [Point]] = [:]
        for (index, date) in days.enumerated() {
            points[date] = Self.points(on: date, index: index, utcOffsetMinutes: utcOffsetMinutes, lines: lines.byName)
        }
        built.keep(points, for: lines.generation)
        return points
    }

    /// Today in the phone's time zone, for the app.
    public static func today(in timeZone: TimeZone = .current, now: Date = Date()) -> LocalDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return LocalDay(year: parts.year ?? 2026, month: parts.month ?? 1, day: parts.day ?? 1)
            ?? LocalDay(year: 2026, month: 1, day: 1)!
    }

    // MARK: HistoryReading

    public func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        value(days.filter { $0 >= start && $0 <= end }.map(summary(of:)))
    }

    public func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        try? await days(from: start, to: end)
    }

    public func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        value(DayDetail(date: date, points: points[date] ?? []))
    }

    /// The same lines at every level: the sample is small enough to draw unsimplified.
    public func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        let chosen = days.filter { Self.contains(period, $0) }
        return value(TrackSet(period: period, level: level, days: chosen.map(track(of:))))
    }

    public func clipCircles() async throws -> [ZoneCircle] { [] }
    public func purgedAreas() async throws -> [PurgedArea] { [] }
    public func invalidate(after target: DeletionTarget) async {}

    // MARK: Values

    public func summary(of date: LocalDay) -> DaySummary {
        let dayPoints = points[date] ?? []
        var distance = 0.0
        var seconds = 0.0
        for (previous, point) in zip(dayPoints, dayPoints.dropFirst()) where !point.breakBefore {
            distance += previous.distance(to: point)
            seconds += point.timestamp.timeIntervalSince(previous.timestamp)
        }
        return DaySummary(
            date: date, distanceMetres: distance, durationSeconds: Int(seconds.rounded()),
            maxSpeed: dayPoints.map(\.speed).max(), pointCount: dayPoints.count)
    }

    /// One line per leg, coloured by its mean speed.
    public func track(of date: LocalDay) -> DayTrack {
        var lines: [TrackLine] = []
        var current: [Point] = []
        func close() {
            guard current.count >= 2 else { return }
            let mean = current.map(\.speed).reduce(0, +) / Double(current.count)
            lines.append(TrackLine(coordinates: current.map(\.coordinate), source: .phone, meanSpeed: mean, visits: 1))
        }
        for point in points[date] ?? [] {
            if point.breakBefore {
                close()
                current = []
            }
            current.append(point)
        }
        close()
        return DayTrack(date: date, lines: lines)
    }

    private func value<Value: Sendable>(_ value: Value) -> HistoryValue<Value> {
        HistoryValue(value: value, origin: .hub, fetchedAt: clock())
    }

    // MARK: Generation

    static func contains(_ period: TrackPeriod, _ date: LocalDay) -> Bool {
        switch period {
        case .all: true
        case let .year(year): date.year == year
        case let .month(year, month): date.year == year && date.month == month
        case let .day(day): date == day
        }
    }

    static func day(_ today: LocalDay, minus days: Int) -> LocalDay? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = DateComponents(year: today.year, month: today.month, day: today.day)
        guard let date = calendar.date(from: parts), let earlier = calendar.date(byAdding: .day, value: -days, to: date)
        else { return nil }
        let result = calendar.dateComponents([.year, .month, .day], from: earlier)
        guard let year = result.year, let month = result.month, let day = result.day else { return nil }
        return LocalDay(year: year, month: month, day: day)
    }

    /// Midnight UTC of `date` as seconds since 1970.
    static func midnight(_ date: LocalDay) -> TimeInterval {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = DateComponents(year: date.year, month: date.month, day: date.day)
        return calendar.date(from: parts)?.timeIntervalSince1970 ?? 0
    }

    /// A point every 10 s along each of the day's legs, in the order they start; each leg starts a new segment.
    /// A per-day start shift and a trip-like speed profile keep the days apart while each leg's mean speed stays
    /// in its band; the lines themselves stay on the road, as a real routine does. Points stay 10 s of cruise
    /// apart in distance, so a slower stretch takes longer, as it would.
    static func points(on date: LocalDay, index: Int, utcOffsetMinutes: Int, lines: [String: [Coordinate]]) -> [Point] {
        let base = midnight(date) - Double(utcOffsetMinutes) * 60
        var result: [Point] = []
        for leg in legIndices(day: index).map({ legs[$0] }).sorted(by: { $0.startHour < $1.startHour }) {
            let route = (lines[leg.route.name] ?? leg.route.bakedLine).map {
                let local = ZoneGeometry.offset(of: $0, from: centre)
                return (east: local.x, north: local.y)
            }
            var time = base + (leg.startHour + Double(index % 3) * 0.25) * 3600
            let spots = sample(route, every: leg.speed * 10)
            let speeds = speedProfile(count: spots.count, cruise: leg.speed, seed: index * 31 + Int(leg.startHour * 4))
            for (step, spot) in spots.enumerated() {
                let coordinate = offset(east: spot.east, north: spot.north)
                if step > 0 { time += leg.speed * 10 / ((speeds[step - 1] + speeds[step]) / 2) }
                result.append(Point(
                    timestamp: Date(timeIntervalSince1970: time), utcOffsetMinutes: utcOffsetMinutes,
                    latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 30, horizontalAccuracy: 5,
                    speed: speeds[step], course: spot.course, source: .phone, breakBefore: step == 0))
            }
        }
        return result
    }

    /// Speeds that move like a trip (A10): pulling away and slowing to the end, an uneven cruise from two
    /// incommensurate waves and, on a drive, a few slow-downs at junctions at uneven gaps. Scaled so the mean is
    /// exactly `cruise`, so each leg keeps its band; never below a crawl, so time between points stays finite.
    static func speedProfile(count: Int, cruise: Double, seed: Int) -> [Double] {
        guard count > 0 else { return [] }
        let phase = Double(seed % 97) * 0.61
        let edge = max(2.0, min(6.0, Double(count) / 8))
        var stops: Set<Int> = []
        if cruise > 8 {
            var next = 14 + seed % 9
            while next < count - 8 {
                stops.formUnion([next - 1, next, next + 1])
                next += 18 + (next * 7 + seed) % 23
            }
        }
        let raw = (0..<count).map { step -> Double in
            let rise = min(1, (Double(step) + 1) / edge, Double(count - step) / edge)
            let wave = 1 + 0.09 * sin(Double(step) * 0.29 + phase) + 0.05 * sin(Double(step) * 0.83 + 2 * phase)
            let junction = stops.contains(step) ? 0.35 : 1
            return max(0.2, rise) * wave * junction
        }
        let mean = raw.reduce(0, +) / Double(count)
        // Capped so a walk never reads as a run at its peak: the bands sit about 1.4 times apart.
        return raw.map { min($0 / mean, 1.3) * cruise }
    }

    /// A position in metres east and north of `centre`, with the course in degrees from north.
    struct Spot {
        let east: Double
        let north: Double
        let course: Double
    }

    /// Positions every `spacing` metres along `route`.
    static func sample(_ route: [(east: Double, north: Double)], every spacing: Double) -> [Spot] {
        guard let start = route.first else { return [] }
        var result: [Spot] = []
        var carried = 0.0
        var lastCourse = 0.0
        for (from, to) in zip(route, route.dropFirst()) {
            let dx = to.east - from.east, dy = to.north - from.north
            let length = (dx * dx + dy * dy).squareRoot()
            guard length > 0 else { continue }
            lastCourse = (atan2(dx, dy) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
            if result.isEmpty { result.append(Spot(east: start.east, north: start.north, course: lastCourse)) }
            var along = spacing - carried
            while along <= length {
                result.append(Spot(east: from.east + dx * along / length, north: from.north + dy * along / length,
                                   course: lastCourse))
                along += spacing
            }
            carried = length - (along - spacing)
        }
        if let end = route.last, carried > 1 { result.append(Spot(east: end.east, north: end.north, course: lastCourse)) }
        return result
    }

    static func offset(east: Double, north: Double) -> Coordinate {
        let radius = Contract.earthRadiusMetres
        let latitude = centre.latitude + north / radius * 180 / .pi
        let longitude = centre.longitude + east / (radius * cos(centre.latitude * .pi / 180)) * 180 / .pi
        return Coordinate(latitude: latitude, longitude: longitude)
    }
}

/// The points built from one generation of the route book, shared by every copy of a `DemoHistory`.
private final class BuiltPoints: Sendable {
    private let state = Mutex<(generation: UInt64, points: [LocalDay: [Point]])?>(nil)

    func points(for generation: UInt64) -> [LocalDay: [Point]]? {
        state.withLock { $0?.generation == generation ? $0?.points : nil }
    }

    func keep(_ points: [LocalDay: [Point]], for generation: UInt64) {
        state.withLock { $0 = (generation, points) }
    }
}
