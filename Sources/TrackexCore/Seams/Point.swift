import Foundation

/// Where a point came from (interface 1). Raw value is the wire spelling.
public enum PointSource: String, Sendable, Hashable, CaseIterable, Codable {
    case phone, watch, health, gpx, timeline, overland

    /// Map priority where sources overlap in time: lower wins. gpx and timeline share the files rank.
    public var priority: Int {
        switch self {
        case .phone: 0
        case .watch: 1
        case .health: 2
        case .gpx, .timeline: 3
        case .overland: 4
        }
    }

    /// Imported sources (health, gpx, timeline), keyed under `Contract.importDeviceID` (DEC-054).
    public var isImport: Bool {
        switch self {
        case .health, .gpx, .timeline: true
        case .phone, .watch, .overland: false
        }
    }
}

/// Stop markers (interface 1). A route segment ends at `arrived`.
public enum PointEvent: String, Sendable, Hashable, Codable {
    case arrived, left
}

/// One location record (interface 1). Behaviour (day key, spacing, codecs) lives in
/// `TrackexCore/Model` and `TrackexCore/Codec`; this declaration is the frozen field set.
public struct Point: Sendable, Hashable {
    /// UTC instant; the wire carries millisecond precision.
    public var timestamp: Date
    /// The device's UTC offset at `timestamp`; the point's day is the local date at this offset.
    public var utcOffsetMinutes: Int
    public var latitude: Double
    public var longitude: Double
    /// Metres; nil when unknown.
    public var altitude: Double?
    /// Metres; negative means unknown.
    public var horizontalAccuracy: Double
    /// Metres per second; negative means unknown.
    public var speed: Double
    /// Degrees from true north; negative means unknown.
    public var course: Double
    public var source: PointSource
    public var event: PointEvent?
    /// A zone-edge point made by `ZoneFiltering`.
    public var synthetic: Bool
    /// No line is drawn from the previous point.
    public var breakBefore: Bool
    /// Simplification must keep this point as a vertex.
    public var keep: Bool
    /// The token of the import run that stored the point on the phone (`trackex_import_run`, DEC-060), so an
    /// undo on the hub removes only rows its own run wrote; nil for tracking points and for imports read
    /// back from anywhere but an upload batch.
    public var importRun: String?
    /// Stored upload ownership, or the original device ID when replaying a submitted body.
    public var uploadDeviceID: String?
    /// Set by a read's scrub, never on the wire: a deleted area or day removed what was recorded just before this
    /// point (or the edge to it crossed a deleted area), so a line starting here starts at a cut, not a real start.
    public var cutBefore: Bool = false
    /// Set by a read's scrub, never on the wire: a deleted area or day removed what was recorded just after this
    /// point of its source, so a line ending here ends at a cut, not a real end.
    public var cutAfter: Bool = false

    public init(
        timestamp: Date,
        utcOffsetMinutes: Int,
        latitude: Double,
        longitude: Double,
        altitude: Double?,
        horizontalAccuracy: Double,
        speed: Double,
        course: Double,
        source: PointSource,
        event: PointEvent? = nil,
        synthetic: Bool = false,
        breakBefore: Bool = false,
        keep: Bool = false,
        importRun: String? = nil,
        uploadDeviceID: String? = nil
    ) {
        self.timestamp = timestamp
        self.utcOffsetMinutes = utcOffsetMinutes
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.course = course
        self.source = source
        self.event = event
        self.synthetic = synthetic
        self.breakBefore = breakBefore
        self.keep = keep
        self.importRun = importRun
        self.uploadDeviceID = uploadDeviceID
    }

    public var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }
}

/// A WGS84 position in degrees.
public struct Coordinate: Sendable, Hashable, Codable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// A zone or a deleted area: centre and radius in metres (10 to 5000).
public struct ZoneCircle: Sendable, Hashable, Codable {
    public var centre: Coordinate
    public var radiusMetres: Double

    public init(centre: Coordinate, radiusMetres: Double) {
        self.centre = centre
        self.radiusMetres = radiusMetres
    }
}

/// A local calendar date (`YYYY-MM-DD` on the wire).
public struct LocalDay: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    /// Nil unless the values form a real Gregorian date.
    public init?(year: Int, month: Int, day: Int) {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        let calendar = Calendar(identifier: .gregorian)
        guard (1...9999).contains(year), components.isValidDate(in: calendar) else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }

    /// Parses exactly `YYYY-MM-DD`.
    public init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard text.count == 10, parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2])
        else { return nil }
        self.init(year: year, month: month, day: day)
    }

    public var description: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func < (lhs: LocalDay, rhs: LocalDay) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let value = LocalDay(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not YYYY-MM-DD"))
        }
        self = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
