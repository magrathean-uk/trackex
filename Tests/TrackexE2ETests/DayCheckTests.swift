import Foundation
import Testing
import TrackexCore
@testable import TrackexE2E

/// Synthetic positions in open ocean, far from any real place.
private let origin = Coordinate(latitude: 10, longitude: -30)
private func north(_ metres: Double) -> Coordinate {
    Coordinate(latitude: origin.latitude + metres / Contract.earthRadiusMetres * 180 / .pi, longitude: origin.longitude)
}

private let testDay = LocalDay("2026-03-05")!
/// 0 m to 600 m north in one segment: the zone at 300 m lies on it without a vertex inside.
private let crossing = TrackLine(coordinates: [north(0), north(600)], source: .phone, meanSpeed: 1, visits: 1)
private let zone = ZoneCircle(centre: north(300), radiusMetres: 100)
private let clear = ZoneCircle(centre: north(5000), radiusMetres: 100)

/// A hub whose tracks replies are scripted per cursor; every other route is unused.
private actor TracksHub: HubAPI {
    private var pages: [String?: TracksPage] = [:]
    private(set) var cursors: [String?] = []

    struct Reply {
        var cursor: String?
        var lines: [TrackLine]
        var next: String?
        var partial = false
    }

    func script(_ replies: [Reply]) {
        pages = Dictionary(uniqueKeysWithValues: replies.map {
            let days = $0.lines.isEmpty ? [] : [DayTrack(date: testDay, lines: $0.lines)]
            return ($0.cursor, TracksPage(period: .day(testDay), level: 0, days: days, cursor: $0.next, partial: $0.partial))
        })
    }

    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<TracksPage> {
        cursors.append(cursor)
        guard let page = pages[cursor] else { throw HubError.rejected(status: 400, code: "invalid_cursor", message: "") }
        return .fresh(page, etag: page.partial ? nil : "\"t\"")
    }

    func pairingState() async -> PairingState { .unpaired }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws { throw HubError.notPaired }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DaysPage> {
        throw HubError.notPaired
    }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        throw HubError.notPaired
    }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

private func point(north metres: Double) -> Point {
    let c = north(metres)
    return Point(timestamp: Date(timeIntervalSince1970: 1_772_712_000), utcOffsetMinutes: 0, latitude: c.latitude,
                 longitude: c.longitude, altitude: nil, horizontalAccuracy: 5, speed: 1, course: 0, source: .phone)
}

@Suite struct DayCheckTests {
    /// #187: a partial tracks reply (the hub left the cold day out) is never read as an empty, clean day.
    @Test func aPartialTracksReplyIsNotComplete() async throws {
        let hub = TracksHub()
        await hub.script([.init(cursor: nil, lines: [], next: "c2"), .init(cursor: "c2", lines: [], next: nil, partial: true)])
        #expect(try await hubTrackLines(hub, testDay, level: 0) == .partial)
        #expect(try await completeTrackLines(hub, testDay, level: 0, deadline: .zero, pause: .milliseconds(1)) == nil)
    }

    /// A complete reply still follows its cursor and returns every page's lines.
    @Test func aCompleteReplyFollowsItsCursor() async throws {
        let hub = TracksHub()
        await hub.script([.init(cursor: nil, lines: [crossing], next: "c2"), .init(cursor: "c2", lines: [crossing], next: nil)])
        #expect(try await hubTrackLines(hub, testDay, level: 0) == .complete([crossing, crossing]))
        #expect(await hub.cursors == [nil, "c2"])
    }

    /// #187: points outside the zone and a level left unjudged (its reply stayed partial) never pass, even though
    /// the segment that would cross the zone is the one missing; with every level complete the crossing fails.
    @Test func anUnjudgedLevelNeverPasses() throws {
        let points = [point(north: 0), point(north: 600)]
        let complete: [(level: Int, lines: [TrackLine]?)] = (0...3).map { ($0, [crossing]) }
        var missing = complete
        missing[3].lines = nil
        missing.indices.forEach { if $0 != 3 { missing[$0].lines = [] } }
        #expect(throws: E2EFailure.self) { try dayVerdict(day: testDay, points: points, zones: [zone], levels: missing) }
        #expect(throws: E2EFailure.self) { try dayVerdict(day: testDay, points: points, zones: [zone], levels: complete) }
        let passed = try dayVerdict(day: testDay, points: points, zones: [clear], levels: complete)
        #expect(passed.contains("4 lines"))
    }

    /// An empty list, bare or under `zones`, is refused: the check would otherwise pass having compared nothing.
    @Test(arguments: ["[]", #"{"zones":[]}"#])
    func aZonesFileWithoutAZoneIsAUsageError(_ text: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-zones-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        #expect(throws: UsageError.self) { try loadZones(file) }
        try Data(#"[{"lat":10,"lon":-30,"radius_m":100}]"#.utf8).write(to: file)
        #expect(try loadZones(file).count == 1)
    }
}
