import Foundation
import Synchronization
import TrackexCore

/// Whether sample data (item 12G) is on, read by every switched seam at call time, from any thread. The shell's
/// `DemoMode` persists it and sets it; nothing here touches the store, the Keychain or the network.
public final class SampleDataSwitch: Sendable {
    private let state: Mutex<Bool>

    public init(isOn: Bool = false) { state = Mutex(isOn) }

    public var isOn: Bool { state.withLock { $0 } }

    public func set(_ isOn: Bool) { state.withLock { $0 = isOn } }
}

/// What a write gets while sample data is on: nothing reaches the store, the outbox or the hub.
public enum SampleDataError: Error, Sendable, Equatable {
    case sampleDataActive
}

/// A fictional history for App Review and "Try with sample data": two weeks of days ending yesterday in a
/// made-up town laid out procedurally around `centre` (a park loop, a river crossing by bike, a street grid, a
/// ring road and a motorway). The shapes are generated here, not traced from any recorded route, and cover all
/// five speed bands (7, 15, 35 and 90 km/h boundaries). Held in memory only; nothing is stored or sent.
public struct DemoHistory: HistoryReading {
    /// The town's centre. Every sample point lies within `maximumReachMetres` of it.
    public static let centre = Coordinate(latitude: 37.3300, longitude: -121.8900)
    public static let maximumReachMetres = 20_000.0
    public static let dayCount = 14

    /// One kind of trip: its route in metres east and north of `centre`, and its speed in metres per second.
    struct Leg: Sendable {
        let name: String
        let route: [(east: Double, north: Double)]
        let speed: Double
        let startHour: Double
    }

    static let legs: [Leg] = [
        Leg(name: "park", route: circle(east: -800, north: 600, radius: 300, steps: 24), speed: 1.4, startHour: 7.5),
        Leg(name: "river", route: [(-800, 300), (-300, 150), (200, -50), (700, -120), (1200, -200)], speed: 3.4,
            startHour: 8.5),
        Leg(name: "streets", route: [(1200, -200), (1200, 400), (1800, 400), (1800, 1000), (2400, 1000), (2400, 1600)],
            speed: 7.0, startHour: 12.25),
        Leg(name: "ring", route: arc(radius: 3000, from: 200, to: 320, steps: 16), speed: 17.0, startHour: 17.0),
        Leg(name: "motorway", route: [(3000, -1500), (7000, -3000), (11000, -4500), (15000, -6000)], speed: 31.0,
            startHour: 18.5)
    ]

    /// Which legs each day uses, by day index: every day walks, the others rotate so all five bands appear.
    static func legIndices(day index: Int) -> [Int] {
        switch index % 4 {
        case 0: [0, 1, 2]
        case 1: [0, 3]
        case 2: [1, 2, 4]
        default: [0, 2, 3, 4]
        }
    }

    public let days: [LocalDay]
    private let points: [LocalDay: [Point]]
    private let clock: @Sendable () -> Date

    /// `today` is excluded: the sample ends yesterday. `utcOffsetMinutes` places the trips at local hours.
    public init(today: LocalDay, utcOffsetMinutes: Int = 0, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.clock = clock
        var points: [LocalDay: [Point]] = [:]
        var days: [LocalDay] = []
        for back in stride(from: Self.dayCount, through: 1, by: -1) {
            guard let date = Self.day(today, minus: back) else { continue }
            let index = Self.dayCount - back
            points[date] = Self.points(on: date, index: index, utcOffsetMinutes: utcOffsetMinutes)
            days.append(date)
        }
        self.days = days
        self.points = points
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

    /// A point every 10 s along each of the day's legs; each leg starts a new segment. A small per-day shift
    /// and a gentle speed wave keep the days apart without leaving their speed band.
    static func points(on date: LocalDay, index: Int, utcOffsetMinutes: Int) -> [Point] {
        let shift = Double(index % 5) * 40 - 80
        let base = midnight(date) - Double(utcOffsetMinutes) * 60
        var result: [Point] = []
        for legIndex in legIndices(day: index) {
            let leg = legs[legIndex]
            let route = leg.route.map { (east: $0.east + shift, north: $0.north + shift / 2) }
            var time = base + (leg.startHour + Double(index % 3) * 0.25) * 3600
            var first = true
            var step = 0
            for spot in sample(route, every: leg.speed * 10) {
                let speed = leg.speed * (1 + 0.06 * sin(Double(step + index) / 3))
                let coordinate = offset(east: spot.east, north: spot.north)
                result.append(Point(
                    timestamp: Date(timeIntervalSince1970: time), utcOffsetMinutes: utcOffsetMinutes,
                    latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 30, horizontalAccuracy: 5,
                    speed: speed, course: spot.course, source: .phone, breakBefore: first))
                first = false
                step += 1
                time += 10
            }
        }
        return result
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

    static func circle(east: Double, north: Double, radius: Double, steps: Int) -> [(east: Double, north: Double)] {
        (0...steps).map { step in
            let angle = Double(step) / Double(steps) * 2 * .pi
            return (east + radius * sin(angle), north + radius * cos(angle))
        }
    }

    static func arc(radius: Double, from: Double, to: Double, steps: Int) -> [(east: Double, north: Double)] {
        (0...steps).map { step in
            let degrees = from + (to - from) * Double(step) / Double(steps)
            return (radius * sin(degrees * .pi / 180), radius * cos(degrees * .pi / 180))
        }
    }
}

// MARK: - Switched seams

/// The history the app reads: the sample while sample data is on, else the real one. Decided per call, so
/// entering or leaving takes effect at the next read and the two never mix in one value.
public struct SampleSwitchedHistory: HistoryReading {
    let real: any HistoryReading
    let sample: any HistoryReading
    let sampleData: SampleDataSwitch

    public init(real: any HistoryReading, sample: any HistoryReading, sampleData: SampleDataSwitch) {
        self.real = real
        self.sample = sample
        self.sampleData = sampleData
    }

    private var current: any HistoryReading { sampleData.isOn ? sample : real }

    public func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        try await current.days(from: start, to: end)
    }

    public func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        await current.savedDays(from: start, to: end)
    }

    public func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { try await current.day(date) }

    public func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        try await current.tracks(period: period, level: level)
    }

    public func clipCircles() async throws -> [ZoneCircle] { try await current.clipCircles() }
    public func purgedAreas() async throws -> [PurgedArea] { try await current.purgedAreas() }
    public func invalidate(after target: DeletionTarget) async { await current.invalidate(after: target) }
}

/// The point sinks while sample data is on: every write is refused, so a watch batch or an import stays with its
/// sender to be sent again once sample data is left, rather than being stored next to the sample or lost.
public struct SampleSwitchedSink: PointSink {
    let real: any PointSink
    let sampleData: SampleDataSwitch

    public init(real: any PointSink, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        return try await real.commit(points, origin: origin, endOfStream: endOfStream)
    }

    public func ackedSeq(installID: UUID) async throws -> Int { try await real.ackedSeq(installID: installID) }

    public func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        return try await real.raiseFloor(installID: installID, ackedThrough: ackedThrough)
    }
}

/// The outbox the features see: no flush while sample data is on (uploads off).
public struct SampleSwitchedOutbox: Outbox {
    let real: any Outbox
    let sampleData: SampleDataSwitch

    public init(real: any Outbox, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func flush() async {
        guard !sampleData.isOn else { return }
        await real.flush()
    }

    public func status() async throws -> OutboxStatus { try await real.status() }
    public func statusUpdates() -> AsyncStream<OutboxStatus> { real.statusUpdates() }
}

/// The zones while sample data is on: read as they are (the watch and the zone gate keep the owner's real
/// zones), never changed, so nothing new reaches the store or its iCloud Keychain backup.
public struct SampleSwitchedZones: ZoneStoring {
    let real: any ZoneStoring
    let sampleData: SampleDataSwitch

    public init(real: any ZoneStoring, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func zones() async throws -> [Zone] { try await real.zones() }

    public func save(_ zone: Zone) async throws {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        try await real.save(zone)
    }

    public func remove(id: UUID) async throws {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        try await real.remove(id: id)
    }

    public func updates() -> AsyncStream<[Zone]> { real.updates() }
}

/// Deletions while sample data is on: refused, since the sample is not the owner's history.
public struct SampleSwitchedDeletions: DeletionCoordinator {
    let real: any DeletionCoordinator
    let sampleData: SampleDataSwitch

    public init(real: any DeletionCoordinator, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        return try await real.delete(target)
    }

    public func state(of id: DeletionID) async throws -> DeletionState { try await real.state(of: id) }
    public func updates(for id: DeletionID) -> AsyncStream<DeletionState> { real.updates(for: id) }
    public func pending() async throws -> [DeletionTicket] { try await real.pending() }
}
