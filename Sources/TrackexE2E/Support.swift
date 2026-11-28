import Darwin
import Foundation
import TrackexCore
import TrackexHubClient

/// A failed end-to-end expectation; the driver prints it and exits 1.
struct E2EFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw E2EFailure(message()) }
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("e2e: \(message)\n".utf8))
}

/// The widest `GET /v1/days` range the hub accepts (3660 days) around every date the tools use.
let historyRange = (from: LocalDay("2020-01-01")!, to: LocalDay("2029-12-31")!)

/// Runs a command to completion and returns its standard output; a non-zero exit is a failure.
@discardableResult
func run(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    try process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        let detail = (String(bytes: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        throw E2EFailure("\(URL(fileURLWithPath: executable).lastPathComponent) exited \(process.terminationStatus): \(detail)")
    }
    return String(bytes: data, encoding: .utf8) ?? ""
}

/// Reads a SQLite database through the system `sqlite3` (queries only read), one row per line, `|` between columns.
func sqlite(_ database: URL, _ query: String) throws -> [[String]] {
    let text = try run("/usr/bin/sqlite3", ["-batch", database.path, query])
    return text.split(separator: "\n").map { $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init) }
}

func countsByDay(_ database: URL, table: String) throws -> [String: Int] {
    var counts: [String: Int] = [:]
    for row in try sqlite(database, "SELECT day, COUNT(*) FROM \(table) GROUP BY day") where row.count == 2 {
        counts[row[0]] = Int(row[1]) ?? -1
    }
    return counts
}

/// A `SecureItemStore` in a directory of 0600 files, so a pairing survives between driver runs.
struct FileSecureItemStore: SecureItemStore {
    let directory: URL

    private func file(_ account: String) -> URL { directory.appendingPathComponent("\(account).secure") }

    func save(_ data: Data, account: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = file(account)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func load(account: String) throws -> Data? {
        try? Data(contentsOf: file(account))
    }

    func delete(account: String) throws {
        try? FileManager.default.removeItem(at: file(account))
    }
}

/// Every point of `GET /v1/days/{date}`, following the cursor.
func hubDayPoints(_ hub: any HubAPI, _ day: LocalDay) async throws -> [Point] {
    var points: [Point] = []
    var cursor: String?
    repeat {
        guard case let .fresh(page, _) = try await hub.day(day, cursor: cursor, ifNoneMatch: nil) else {
            throw E2EFailure("GET /v1/days/\(day) answered 304 without If-None-Match")
        }
        points += page.points
        cursor = page.cursor
    } while cursor != nil
    return points
}

/// `point_count` per date of `GET /v1/days` over `historyRange`, following the cursor.
func hubDayCounts(_ hub: any HubAPI) async throws -> [String: Int] {
    var counts: [String: Int] = [:]
    var cursor: String?
    repeat {
        guard case let .fresh(page, _) = try await hub.days(
            from: historyRange.from, to: historyRange.to, cursor: cursor, ifNoneMatch: nil) else {
            throw E2EFailure("GET /v1/days answered 304 without If-None-Match")
        }
        for summary in page.days { counts[summary.date.description] = summary.pointCount }
        cursor = page.cursor
    } while cursor != nil
    return counts
}

/// One day's lines at one level as the hub answered them: complete, or partial (a cold day past the hub's build
/// budget is left out of a `no-store` reply, `TracksPage.partial`), which says nothing about the day's geometry.
enum DayTrackLines: Equatable {
    case complete([TrackLine])
    case partial
}

/// Every line of `GET /v1/tracks?period=day` at one level, following the cursor; `.partial` as soon as a page is.
func hubTrackLines(_ hub: any HubAPI, _ day: LocalDay, level: Int) async throws -> DayTrackLines {
    var lines: [TrackLine] = []
    var cursor: String?
    repeat {
        guard case let .fresh(page, _) = try await hub.tracks(
            period: .day(day), level: level, cursor: cursor, ifNoneMatch: nil) else {
            throw E2EFailure("GET /v1/tracks answered 304 without If-None-Match")
        }
        if page.partial { return .partial }
        lines += page.days.filter { $0.date == day }.flatMap(\.lines)
        cursor = page.cursor
    } while cursor != nil
    return .complete(lines)
}

/// `hubTrackLines` asked again while the hub builds the day, every `pause`, until `deadline` has passed; nil
/// when the reply is still partial then.
func completeTrackLines(
    _ hub: any HubAPI, _ day: LocalDay, level: Int, deadline: Duration = .seconds(120), pause: Duration = .seconds(5)
) async throws -> [TrackLine]? {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: deadline)
    while true {
        if case let .complete(lines) = try await hubTrackLines(hub, day, level: level) { return lines }
        guard clock.now.advanced(by: pause) <= end else { return nil }
        try await Task.sleep(for: pause)
    }
}

/// Plane geometry around a circle centre (local equirectangular projection, contract earth radius).
enum Plane {
    static func offset(_ c: Coordinate, from centre: Coordinate) -> (x: Double, y: Double) {
        let r = Contract.earthRadiusMetres
        let lat0 = centre.latitude * .pi / 180
        let x = (c.longitude - centre.longitude) * .pi / 180 * cos(lat0) * r
        let y = (c.latitude - centre.latitude) * .pi / 180 * r
        return (x, y)
    }

    /// Distance from the circle centre to the segment `a`-`b`, in metres.
    static func distance(from centre: Coordinate, toSegment a: Coordinate, _ b: Coordinate) -> Double {
        let p = offset(a, from: centre)
        let q = offset(b, from: centre)
        let dx = q.x - p.x
        let dy = q.y - p.y
        let length2 = dx * dx + dy * dy
        let t = length2 == 0 ? 0 : max(0, min(1, -(p.x * dx + p.y * dy) / length2))
        let x = p.x + t * dx
        let y = p.y + t * dy
        return (x * x + y * y).squareRoot()
    }

    static func inside(_ c: Coordinate, _ circle: ZoneCircle) -> Bool {
        let o = offset(c, from: circle.centre)
        return (o.x * o.x + o.y * o.y).squareRoot() < circle.radiusMetres
    }

    /// True when the line enters the circle by more than the contract's rim tolerance.
    static func enters(_ line: [Coordinate], _ circle: ZoneCircle) -> Bool {
        let limit = circle.radiusMetres - Contract.rimToleranceMetres
        if line.count == 1 { return distance(from: circle.centre, toSegment: line[0], line[0]) < limit }
        return zip(line, line.dropFirst()).contains { distance(from: circle.centre, toSegment: $0, $1) < limit }
    }
}

/// A free loopback TCP port, chosen by the kernel.
func freeLoopbackPort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw E2EFailure("socket failed") }
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
            bind(fd, pointer, len) == 0 && getsockname(fd, pointer, &len) == 0
        }
    }
    guard bound else { throw E2EFailure("cannot bind a loopback port") }
    return Int(UInt16(bigEndian: addr.sin_port))
}
