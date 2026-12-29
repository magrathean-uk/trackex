import Foundation
import TrackexCore
import TrackexHubClient

/// Reads one day from a live hub with a tool bearer and fails when the day has no points, a point lies
/// inside a zone, or a line at any level enters a zone. A level whose tracks reply stays partial (the hub has
/// not built the day yet) leaves the day unjudged, which fails too (#187). It only reads: GET requests, the
/// credential kept in memory. Output names counts and levels, never coordinates.
func dayCheck(day: LocalDay, zonesFile: URL, environment: [String: String]) async throws {
    let zones = try loadZones(zonesFile)
    guard let urlText = environment["TRACKEX_HUB_URL"], let url = URL(string: urlText), url.scheme == "https",
          let pin = environment["TRACKEX_HUB_PIN"], let bearer = environment["TRACKEX_HUB_BEARER"], !bearer.isEmpty
    else { throw UsageError("TRACKEX_HUB_URL (https), TRACKEX_HUB_PIN and TRACKEX_HUB_BEARER must be set") }

    let secure = InMemorySecureItemStore()
    let record: [String: Any] = [
        "hubURL": url.absoluteString, "tlsPin": pin.lowercased(), "deviceID": UUID().uuidString, "bearer": bearer,
        "expiresAtMilliseconds": Int64(Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000),
        "atMaxLifetime": false, "rePairRequired": false
    ]
    try secure.save(JSONSerialization.data(withJSONObject: record), account: "device.v1")
    let hub = HubClient(secureStore: secure, requestTimeout: 20)
    guard case .paired = await hub.pairingState() else { throw UsageError("TRACKEX_HUB_PIN is not a SHA-256 pin") }

    let points = try await hubDayPoints(hub, day)
    var levels: [(level: Int, lines: [TrackLine]?)] = []
    for level in 0...3 { levels.append((level, try await completeTrackLines(hub, day, level: level))) }
    print(try dayVerdict(day: day, points: points, zones: zones, levels: levels))
}

/// The day check's verdict: the line to print when every point and every line at every level stays outside
/// every zone. Throws with every failure found, and when a level's lines are missing (nil: the hub's reply
/// stayed partial) the day is unjudged and never passes.
func dayVerdict(day: LocalDay, points: [Point], zones: [ZoneCircle], levels: [(level: Int, lines: [TrackLine]?)]) throws
    -> String {
    var failures: [String] = []
    if points.isEmpty { failures.append("day \(day) has no points") }
    for (index, zone) in zones.enumerated() {
        let inside = points.filter { Plane.inside($0.coordinate, zone) }.count
        if inside > 0 { failures.append("\(inside) point(s) lie inside zone \(index + 1)") }
    }
    var lineCount = 0
    for (level, lines) in levels {
        guard let lines else {
            failures.append("unjudged: the hub's level \(level) tracks stayed partial")
            continue
        }
        lineCount += lines.count
        for (index, zone) in zones.enumerated() {
            let entering = lines.filter { Plane.enters($0.coordinates, zone) }.count
            if entering > 0 { failures.append("\(entering) line(s) at level \(level) enter zone \(index + 1)") }
        }
    }
    guard failures.isEmpty else { throw E2EFailure("day-check \(day): " + failures.joined(separator: "; ")) }
    return "day-check \(day): \(points.count) points and \(lineCount) lines at levels 0-3 stay outside \(zones.count) zone(s)"
}

struct UsageError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// A zones file: a JSON array of `{"lat","lon","radius_m"}` (the watch context's zone shape), or an
/// object with such an array under `zones`. An empty list is a usage error, and so are a member named twice and a
/// value that is not a number: either could make the check use a circle the file does not plainly say.
func loadZones(_ file: URL) throws -> [ZoneCircle] {
    guard let data = try? Data(contentsOf: file) else { throw UsageError("cannot read the zones file") }
    // A raw zero byte means UTF-16 or UTF-32, which JSONSerialization reads but the member scan below cannot.
    guard !data.contains(0) else { throw UsageError("the zones file must be UTF-8") }
    let json = try? JSONSerialization.jsonObject(with: data)
    if json != nil, repeatsMember(data) { throw UsageError("the zones file names a member twice") }
    guard let list = (json as? [[String: Any]]) ?? ((json as? [String: Any])?["zones"] as? [[String: Any]]) else {
        throw UsageError("zones file must be a JSON array of {lat, lon, radius_m}")
    }
    // With no zone every check below passes without looking at anything, which must not read as a clean day.
    guard !list.isEmpty else { throw UsageError("the zones file holds no zone, so there is nothing to check") }
    return try list.map { entry in
        guard let lat = number(entry["lat"]), let lon = number(entry["lon"]),
              let radius = number(entry["radius_m"]), (-90...90).contains(lat),
              (-180...180).contains(lon), Contract.circleRadiusRange.contains(radius) else {
            throw UsageError("invalid zone entry in \(file.lastPathComponent)")
        }
        return ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: radius)
    }
}

/// A JSON number; `true` and `false` also arrive as `NSNumber` and are refused.
private func number(_ value: Any?) -> Double? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number.doubleValue
}

/// Whether any object in `data`, already known to be UTF-8 JSON, names a member twice (compared after
/// unescaping). `JSONSerialization` would keep only one of the values.
private func repeatsMember(_ data: Data) -> Bool {
    let bytes = [UInt8](data)
    var open: [Set<String>] = []  // one per unclosed object
    var index = 0
    while index < bytes.count {
        if bytes[index] == UInt8(ascii: "{") {
            open.append([])
        } else if bytes[index] == UInt8(ascii: "}") {
            _ = open.popLast()
        } else if bytes[index] == UInt8(ascii: "\"") {
            var end = index + 1
            while end < bytes.count, bytes[end] != UInt8(ascii: "\"") { end += bytes[end] == UInt8(ascii: "\\") ? 2 : 1 }
            guard end < bytes.count else { return false }
            var next = end + 1
            while next < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[next]) { next += 1 }
            // Only a member name is followed by a colon.
            if next < bytes.count, bytes[next] == UInt8(ascii: ":"), !open.isEmpty,
               let name = (try? JSONSerialization.jsonObject(
                   with: Data(bytes[index...end]), options: .fragmentsAllowed)) as? String,
               !open[open.count - 1].insert(name).inserted {
                return true
            }
            index = end
        }
        index += 1
    }
    return false
}

/// The day-check fixture for `tools/e2e/tests`: pairs with a running scratch hub, uploads one known day
/// through the outbox and writes the pairing (for a stand-in `op-cached`) and three zone files.
func seedDay(hubBinary: URL, config: URL, work: URL) async throws {
    let invite = try run(hubBinary.path, ["--config", config.path, "invite"])
    guard let object = try JSONSerialization.jsonObject(with: Data(invite.utf8)) as? [String: Any],
          let url = (object["hub_url"] as? String).flatMap(URL.init(string:)),
          let pin = object["tls_pin"] as? String, let code = object["code"] as? String else {
        throw E2EFailure("unexpected invite output")
    }
    let phone = try Phone(directory: work.appendingPathComponent("phone"))
    _ = try await phone.client.pair(HubInvitation(hubURL: url, tlsPin: pin, code: code, expiresAt: Date()),
                                    deviceName: "e2e day-check")
    // 20 points, a 2.2 km leg in one minute, then 10 more points; all on the first test day.
    var points = Track.points(day: 0, count: 20, step: 30)
    points += (0..<10).map { i in
        Track.point(day: 0, index: 20 + i, step: 30, shift: 30,
                    at: Track.coordinate(90 + i))
    }
    try expect(try await phone.record(points) == points.count, "fixture points not stored")
    await phone.outbox.flush(trigger: .relaunch)
    try expect(try await phone.outbox.status().pendingPoints == 0, "fixture points not uploaded")

    let credential = try phone.storedCredential()
    let op = work.appendingPathComponent("op")
    try FileManager.default.createDirectory(at: op, withIntermediateDirectories: true)
    for (field, value) in [("hub_url", url.absoluteString), ("tls_pin", pin), ("bearer", credential["bearer"] as? String ?? "")] {
        let file = op.appendingPathComponent(field)
        try Data(value.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    let gapStart = Track.coordinate(19)
    let gapEnd = Track.coordinate(90)
    let midpoint = Coordinate(latitude: (gapStart.latitude + gapEnd.latitude) / 2,
                              longitude: (gapStart.longitude + gapEnd.longitude) / 2)
    let zones: [(name: String, circle: ZoneCircle)] = [
        ("zones-clear.json", ZoneCircle(centre: Coordinate(latitude: Track.origin.latitude - 1,
                                                           longitude: Track.origin.longitude), radiusMetres: 500)),
        ("zones-point.json", ZoneCircle(centre: Track.coordinate(5), radiusMetres: 50)),
        ("zones-line.json", ZoneCircle(centre: midpoint, radiusMetres: 100))
    ]
    for zone in zones {
        let c = zone.circle
        let body = [["lat": c.centre.latitude, "lon": c.centre.longitude, "radius_m": c.radiusMetres]]
        try JSONSerialization.data(withJSONObject: body).write(to: work.appendingPathComponent(zone.name))
    }
    print(points[0].day)
}
