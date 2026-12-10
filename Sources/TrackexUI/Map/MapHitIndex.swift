import Foundation
import TrackexCore

/// An index of the lines of a set of days by their box in degrees (M4), so a tap measures only the lines whose
/// box comes within the tap tolerance instead of every vertex of the history. Built off the main actor with the
/// drawn days (`MapModel.accept`); the lines it returns go through `MapHitTest` as before, so the result is the
/// same as a full scan: a line outside the widened box is further than the tolerance from the tap.
struct MapHitIndex: Sendable {
    private struct Entry: Sendable {
        var day: Int
        var line: Int
        var south, north, west, east: Double
    }

    private let days: [DayTrack]
    /// Entries ordered by their west edge, with those edges and the widest span, as `GlowOverlayContent`.
    private let entries: [Entry]
    private let sortedWest: [Double]
    private let widest: Double

    init(days: [DayTrack]) {
        self.days = days
        var built: [Entry] = []
        for (dayIndex, day) in days.enumerated() {
            for (lineIndex, line) in day.lines.enumerated() where !line.coordinates.isEmpty {
                var south = Double.infinity, north = -Double.infinity, west = Double.infinity, east = -Double.infinity
                for c in line.coordinates {
                    south = min(south, c.latitude)
                    north = max(north, c.latitude)
                    west = min(west, c.longitude)
                    east = max(east, c.longitude)
                }
                built.append(Entry(day: dayIndex, line: lineIndex, south: south, north: north, west: west, east: east))
            }
        }
        built.sort { $0.west < $1.west }
        entries = built
        sortedWest = built.map(\.west)
        widest = built.map { $0.east - $0.west }.max() ?? 0
    }

    static let empty = MapHitIndex(days: [])

    /// The days with only their lines whose box, widened by `toleranceMetres`, holds `coordinate`; in index order
    /// of the days, each day once.
    func candidates(at coordinate: Coordinate, toleranceMetres: Double) -> [DayTrack] {
        guard !entries.isEmpty, toleranceMetres.isFinite, toleranceMetres >= 0 else { return [] }
        let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        // A little wider than the local plane `MapHitTest` measures on, so rounding never drops a hit.
        let dLat = toleranceMetres / metresPerDegree * 1.01 + 1e-9
        let cosine = max(cos(coordinate.latitude * .pi / 180), 1e-6)
        let dLon = min(360, toleranceMetres / (metresPerDegree * cosine) * 1.01 + 1e-9)
        var ranges = [(coordinate.longitude - dLon, coordinate.longitude + dLon)]
        // The tap's reach over the antimeridian: also look on the other side.
        if coordinate.longitude - dLon < -180 { ranges.append((coordinate.longitude - dLon + 360, 180)) }
        if coordinate.longitude + dLon > 180 { ranges.append((-180, coordinate.longitude + dLon - 360)) }
        var lines: [Int: [Int]] = [:]
        for (low, high) in ranges {
            let start = lowerBound(low - widest), end = lowerBound(high.nextUp)
            guard start < end else { continue }
            for entry in entries[start..<end] where entry.east >= low && entry.west <= high
                && entry.north >= coordinate.latitude - dLat && entry.south <= coordinate.latitude + dLat {
                lines[entry.day, default: []].append(entry.line)
            }
        }
        return lines.keys.sorted().map { dayIndex in
            let day = days[dayIndex]
            let kept = Set(lines[dayIndex] ?? [])
            return DayTrack(date: day.date, lines: day.lines.indices.filter(kept.contains).map { day.lines[$0] })
        }
    }

    private func lowerBound(_ value: Double) -> Int {
        var low = 0, high = sortedWest.count
        while low < high {
            let mid = (low + high) / 2
            if sortedWest[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
