import Foundation
import TrackexCore
import TrackexHubClient
import TrackexStore

/// The phone side as the app wires it: the real GRDB store on disk, the pinned `HubClient` (bearer in a
/// file-backed secure store), `StoreOutbox` and `OutboxDeletionCoordinator`. Requests pass through a
/// `ScriptedHub` so a scenario can act at exact points; the automatic retry waits an hour, so only the
/// scenario's own relaunch flushes send.
struct Phone {
    static let deviceID = "e2e-phone"

    let directory: URL
    let store: PhoneStore
    let client: HubClient
    let hub: ScriptedHub
    let outbox: StoreOutbox
    let coordinator: OutboxDeletionCoordinator

    var database: URL { directory.appendingPathComponent("phone.sqlite") }

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = try PhoneStore(path: directory.appendingPathComponent("phone.sqlite").path)
        client = HubClient(secureStore: FileSecureItemStore(directory: directory.appendingPathComponent("secure")),
                           requestTimeout: 10)
        hub = ScriptedHub(real: client)
        outbox = StoreOutbox(store: store, hub: hub, deviceID: Self.deviceID,
                             backoff: OutboxBackoff(initial: 3600, maximum: 3600))
        coordinator = OutboxDeletionCoordinator(store: store, outbox: outbox, flushOnDelete: false)
    }

    /// Commits phone points in tracking-sized chunks and returns how many the store kept.
    func record(_ points: [Point]) async throws -> Int {
        var stored = 0
        var start = 0
        while start < points.count {
            let end = min(start + 500, points.count)
            let receipt = try await store.pointSink.commit(
                Array(points[start..<end]), origin: .phone, endOfStream: end == points.count)
            stored += receipt.stored
            start = end
        }
        return stored
    }

    /// The bearer the pairing stored, for the day-check fixture only.
    func storedCredential() throws -> [String: Any] {
        let url = directory.appendingPathComponent("secure/device.v1.secure")
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw E2EFailure("no stored pairing")
        }
        return object
    }
}

/// Synthetic tracks: a walk north from a fixed origin, one day per index, at UTC+2.
enum Track {
    static let origin = Coordinate(latitude: 46.5, longitude: 7.5)
    /// 06:00 UTC on the first test day (a June day; local time UTC+2).
    static let firstMorning = Date(timeIntervalSince1970: 1_780_272_000 + 6 * 3600)
    static let utcOffsetMinutes = 120

    static func coordinate(_ index: Int) -> Coordinate {
        Coordinate(latitude: origin.latitude + Double(index) * 0.0003,
                   longitude: origin.longitude + 0.0002 * sin(Double(index) / 50))
    }

    static func point(day: Int, index: Int, step: TimeInterval, shift: TimeInterval = 0,
                      source: PointSource = .phone, at coordinate: Coordinate? = nil) -> Point {
        let c = coordinate ?? self.coordinate(index)
        return Point(timestamp: firstMorning.addingTimeInterval(Double(day) * 86_400 + shift + Double(index) * step),
                     utcOffsetMinutes: utcOffsetMinutes, latitude: c.latitude, longitude: c.longitude, altitude: 400,
                     horizontalAccuracy: 5, speed: 33 / step, course: 0, source: source)
    }

    static func points(day: Int, count: Int, step: TimeInterval, shift: TimeInterval = 0,
                       source: PointSource = .phone) -> [Point] {
        (0..<count).map { point(day: day, index: $0, step: step, shift: shift, source: source) }
    }
}

/// Per-day point counts of `GET /v1/days` must equal the phone store's, and their sum the hub database's.
func compareDays(phone: Phone, hub: ScratchHub, expectedTotal: Int?) async throws {
    let phoneCounts = try countsByDay(phone.database, table: "point")
    let hubCounts = try await hubDayCounts(phone.client)
    let hubTotal = try hub.storedPoints()
    if let expectedTotal {
        try expect(hubTotal == expectedTotal, "hub holds \(hubTotal) points, expected exactly \(expectedTotal)")
    }
    try expect(hubCounts.values.reduce(0, +) == hubTotal,
               "GET /v1/days counts \(hubCounts.values.reduce(0, +)) points but the hub holds \(hubTotal)")
    for day in Set(hubCounts.keys).union(phoneCounts.keys).sorted() {
        try expect(hubCounts[day] == phoneCounts[day],
                   "day \(day): GET /v1/days point_count \(hubCounts[day] ?? 0), phone store \(phoneCounts[day] ?? 0)")
    }
    log("per-day counts match on \(hubCounts.count) day(s), \(hubTotal) points")
}
