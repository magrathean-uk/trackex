import Foundation

extension Point {
    /// 0001-01-01T00:00:00 to 9999-12-31T23:59:59.999, as milliseconds since the epoch.
    private static let calendarMilliseconds: ClosedRange<Int64> = -62_135_596_800_000...253_402_300_799_999

    private var localMilliseconds: Int64 { timestamp.epochMilliseconds + Int64(utcOffsetMinutes) * 60_000 }

    /// Whether both the instant and the local date lie in years 1 to 9999. A point outside them has no day, and must
    /// not be given a neighbouring one. Every way into the app checks this first: the decoders, the Watch's fix
    /// admission, the zone filter and the store.
    public var hasDay: Bool {
        Self.calendarMilliseconds.contains(timestamp.epochMilliseconds) && Self.calendarMilliseconds.contains(localMilliseconds)
    }

    /// The local calendar date at the point's own UTC offset (interface 1), nil without one (`hasDay`).
    public var calendarDay: LocalDay? { hasDay ? day : nil }

    /// `calendarDay` of a point that has been checked, as every stored one has.
    public var day: LocalDay {
        let days = CivilTime.floorDiv(CivilTime.floorDiv(localMilliseconds, 1000), 86_400)
        let c = CivilTime.civilFromDays(Int(days))
        // The civil algorithm only yields real dates, and `hasDay` bounds the year.
        return LocalDay(year: c.year, month: c.month, day: c.day)!
    }

    /// Haversine distance in metres (docs/api/hub-v1.md, geometry definitions).
    public func distance(to other: Point) -> Double {
        Geo.haversine(coordinate, other.coordinate)
    }
}

/// Geometry shared by spacing and zones, using the contract's Earth radius.
enum Geo {
    static func haversine(_ a: Coordinate, _ b: Coordinate) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * Contract.earthRadiusMetres * asin(min(1, sqrt(h)))
    }

    /// Planar distance in the equirectangular projection around `origin` (hub-v1 geometry definitions).
    static func planarDistance(from origin: Coordinate, to p: Coordinate) -> Double {
        ZoneGeometry.distance(from: origin, to: p)
    }
}

/// Interface 1 JSON form (`point.schema.json`): every member present, `lat`/`lon`, `utc_offset_min`.
extension Point: Codable {
    private enum Key: String, CodingKey {
        case timestamp, utcOffsetMin = "utc_offset_min", lat, lon, altitude
        case horizontalAccuracy = "horizontal_accuracy", speed, course, source, event
        case synthetic, breakBefore = "break_before", keep
        case cutBefore = "cut_before", cutAfter = "cut_after"
    }

    /// Set to true in an encoder's or decoder's `userInfo` for the phone's history cache form: the wire form plus
    /// the scrub's cut flags (`cutBefore`, `cutAfter`), written only when set, so an offline reload keeps them
    /// (APP-01). A cache written without them reads as no flags; the wire form never carries them.
    public static let cacheFormKey = CodingUserInfoKey(rawValue: "trackex.point.cacheForm")!

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let text = try c.decode(String.self, forKey: .timestamp)
        guard let stamp = CivilTime.parse(text) else {
            throw DecodingError.dataCorruptedError(forKey: .timestamp, in: c, debugDescription: "not an ISO 8601 date-time with offset")
        }
        let offset = try c.decode(Int.self, forKey: .utcOffsetMin)
        let lat = try c.decode(Double.self, forKey: .lat)
        let lon = try c.decode(Double.self, forKey: .lon)
        guard (-840...840).contains(offset) else {
            throw DecodingError.dataCorruptedError(forKey: .utcOffsetMin, in: c, debugDescription: "offset out of range")
        }
        guard (-90...90).contains(lat), (-180...180).contains(lon) else {
            throw DecodingError.dataCorruptedError(forKey: .lat, in: c, debugDescription: "coordinate out of range")
        }
        let altitude: Double? = try c.decodeNil(forKey: .altitude) ? nil : c.decode(Double.self, forKey: .altitude)
        let event: PointEvent? = try c.decodeNil(forKey: .event) ? nil : c.decode(PointEvent.self, forKey: .event)
        self.init(
            timestamp: Date(epochMilliseconds: stamp.epochMilliseconds),
            utcOffsetMinutes: offset, latitude: lat, longitude: lon, altitude: altitude,
            horizontalAccuracy: try c.decode(Double.self, forKey: .horizontalAccuracy),
            speed: try c.decode(Double.self, forKey: .speed),
            course: try c.decode(Double.self, forKey: .course),
            source: try c.decode(PointSource.self, forKey: .source), event: event,
            synthetic: try c.decode(Bool.self, forKey: .synthetic),
            breakBefore: try c.decode(Bool.self, forKey: .breakBefore),
            keep: try c.decode(Bool.self, forKey: .keep))
        if decoder.userInfo[Self.cacheFormKey] as? Bool == true {
            guard hasDay else {
                throw DecodingError.dataCorruptedError(
                    forKey: .timestamp, in: c, debugDescription: "the local date is outside years 1 to 9999")
            }
            cutBefore = try c.decodeIfPresent(Bool.self, forKey: .cutBefore) ?? false
            cutAfter = try c.decodeIfPresent(Bool.self, forKey: .cutAfter) ?? false
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(CivilTime.format(epochMilliseconds: timestamp.epochMilliseconds, offsetMinutes: 0), forKey: .timestamp)
        try c.encode(utcOffsetMinutes, forKey: .utcOffsetMin)
        try c.encode(latitude, forKey: .lat)
        try c.encode(longitude, forKey: .lon)
        if let altitude { try c.encode(altitude, forKey: .altitude) } else { try c.encodeNil(forKey: .altitude) }
        try c.encode(horizontalAccuracy, forKey: .horizontalAccuracy)
        try c.encode(speed, forKey: .speed)
        try c.encode(course, forKey: .course)
        try c.encode(source, forKey: .source)
        if let event { try c.encode(event, forKey: .event) } else { try c.encodeNil(forKey: .event) }
        try c.encode(synthetic, forKey: .synthetic)
        try c.encode(breakBefore, forKey: .breakBefore)
        try c.encode(keep, forKey: .keep)
        if encoder.userInfo[Self.cacheFormKey] as? Bool == true {
            if cutBefore { try c.encode(true, forKey: .cutBefore) }
            if cutAfter { try c.encode(true, forKey: .cutAfter) }
        }
    }
}
