import Foundation
import TrackexCore

/// Decoders for the interface 4 history replies (`days`, `day-detail` and `tracks` schemas).
extension HubWire {
    static func daysPage(_ data: Data) throws -> DaysPage {
        let object = try WireObject.parse(data, "days reply", required: ["days", "cursor"])
        let days = try object.array("days").enumerated().map { index, any in
            let day = try WireObject(any, "days[\(index)]",
                                     required: ["date", "distance_m", "duration_s", "max_speed_mps", "point_count"])
            return DaySummary(date: try day.day("date"), distanceMetres: try day.number("distance_m", in: WireObject.nonNegative),
                              durationSeconds: try day.integer("duration_s"),
                              maxSpeed: try day.nullableNumber("max_speed_mps", in: WireObject.nonNegative),
                              pointCount: try day.integer("point_count"))
        }
        return DaysPage(days: days, cursor: try object.cursor())
    }

    static func dayDetailPage(_ data: Data) throws -> DayDetailPage {
        let object = try WireObject.parse(data, "day reply", required: ["date", "points", "cursor"])
        let raw = try object.array("points")
        guard raw.count <= 5000 else { throw HubWireError("day reply has more than 5000 points") }
        let points = try raw.enumerated().map { index, any in try point(any, "points[\(index)]") }
        return DayDetailPage(date: try object.day("date"), points: points, cursor: try object.cursor())
    }

    static let pointMembers: Set<String> = [
        "timestamp", "utc_offset_min", "lat", "lon", "altitude", "horizontal_accuracy", "speed", "course", "source",
        "event", "synthetic", "break_before", "keep"
    ]

    /// `point.schema.json`.
    static func point(_ any: Any, _ context: String) throws -> Point {
        let object = try WireObject(any, context, required: pointMembers)
        let event: PointEvent? = object.isNull("event") ? nil : try object.choice("event", as: PointEvent.self)
        let point = Point(
            timestamp: try object.utcDate("timestamp"), utcOffsetMinutes: try object.integer("utc_offset_min", in: -840...840),
            latitude: try object.number("lat", in: -90...90), longitude: try object.number("lon", in: -180...180),
            altitude: try object.nullableNumber("altitude"),
            horizontalAccuracy: try object.number("horizontal_accuracy", in: -1...WireObject.nonNegative.upperBound),
            speed: try object.number("speed", in: -1...WireObject.nonNegative.upperBound),
            course: try course(object), source: try object.choice("source", as: PointSource.self), event: event,
            synthetic: try object.bool("synthetic"), breakBefore: try object.bool("break_before"), keep: try object.bool("keep"))
        guard point.hasDay else { throw HubWireError("\(context) has a local date outside years 1 to 9999") }
        return point
    }

    private static func course(_ object: WireObject) throws -> Double {
        let value = try object.number("course", in: -1...360)
        guard value < 360 else { throw HubWireError("\(object.context).course is not below 360") }
        return value
    }

    static func tracksPage(_ data: Data) throws -> TracksPage {
        let object = try WireObject.parse(data, "tracks reply", required: ["type", "period", "at", "level", "features", "cursor"])
        guard try object.string("type") == "FeatureCollection" else { throw HubWireError("tracks reply is not a FeatureCollection") }
        let at: String? = object.isNull("at") ? nil : try object.string("at", pattern: #"^\d{4}(-\d{2}(-\d{2})?)?$"#)
        let period = try trackPeriod(try object.string("period"), at: at)
        let days = try object.array("features").enumerated().map { index, any in try dayTrack(any, "features[\(index)]") }
        return TracksPage(period: period, level: try object.integer("level", in: 0...3), days: days, cursor: try object.cursor())
    }

    /// `period` and `at` back to a `TrackPeriod`; `at` must have the shape the period implies.
    static func trackPeriod(_ period: String, at: String?) throws -> TrackPeriod {
        let parts = at?.split(separator: "-").compactMap { Int($0) } ?? []
        switch (period, parts.count) {
        case ("all", 0) where at == nil:
            return .all
        case ("year", 1):
            return .year(parts[0])
        case ("month", 2) where (1...12).contains(parts[1]):
            return .month(year: parts[0], month: parts[1])
        case ("day", 3):
            if let at, let day = LocalDay(at) { return .day(day) }
        default:
            break
        }
        throw HubWireError("tracks reply period \(period) does not match at \(at ?? "null")")
    }

    private static func dayTrack(_ any: Any, _ context: String) throws -> DayTrack {
        let feature = try WireObject(any, context, required: ["type", "geometry", "properties"])
        guard try feature.string("type") == "Feature" else { throw HubWireError("\(context) is not a Feature") }
        let geometry = try WireObject(feature.values["geometry"], "\(context).geometry", required: ["type", "coordinates"])
        guard try geometry.string("type") == "MultiLineString" else { throw HubWireError("\(context) is not a MultiLineString") }
        let properties = try WireObject(feature.values["properties"], "\(context).properties", required: ["date", "lines"])
        let coordinates = try geometry.array("coordinates")
        let lines = try properties.array("lines")
        guard !coordinates.isEmpty, coordinates.count == lines.count else {
            throw HubWireError("\(context) needs one lines entry per line and at least one line")
        }
        let trackLines = try zip(coordinates, lines).enumerated().map { index, pair in
            try trackLine(pair.0, pair.1, "\(context).lines[\(index)]")
        }
        return DayTrack(date: try properties.day("date"), lines: trackLines)
    }

    private static func trackLine(_ coordinates: Any, _ line: Any, _ context: String) throws -> TrackLine {
        let info = try WireObject(line, context, required: ["source", "mean_speed_mps", "visits"])
        guard let positions = coordinates as? [Any], positions.count >= 2 else {
            throw HubWireError("\(context) has fewer than two positions")
        }
        let path = try positions.map { position in
            guard let pair = position as? [NSNumber], pair.count == 2, !pair.contains(where: WireObject.isBoolean),
                  (-180...180).contains(pair[0].doubleValue), (-90...90).contains(pair[1].doubleValue) else {
                throw HubWireError("\(context) has a position that is not [lon, lat]")
            }
            return Coordinate(latitude: pair[1].doubleValue, longitude: pair[0].doubleValue)
        }
        return TrackLine(coordinates: path, source: try info.choice("source", as: PointSource.self),
                         meanSpeed: try info.nullableNumber("mean_speed_mps", in: WireObject.nonNegative),
                         visits: try info.integer("visits", in: 1...Int.max))
    }
}
