import Foundation
import TrackexCore

public struct WatchPayloadError: Error, Equatable, CustomStringConvertible {
    public var description: String

    public init(_ description: String) { self.description = description }
}

/// Encodes and decodes the interface 7 bodies as UTF-8 JSON (docs/api/hub-v1.md, interface 7).
/// Decoding follows the JSON Schemas exactly: every member required, no unknown member, UTC
/// timestamps with at most millisecond precision, ranges as declared. Encoding emits sorted keys
/// and decodes its own output before returning it, so it never produces a body the peer rejects.
public enum WatchPayloadCodec {
    /// WatchConnectivity dictionaries carry one key whose value is the JSON body as `Data`,
    /// because property lists cannot hold null.
    public static let payloadKey = "payload"

    public static func encode(_ context: PhoneContext) throws -> Data {
        try roundTrip(WirePhoneContext(context))
    }

    public static func encode(_ batch: WatchBatch) throws -> Data {
        try roundTrip(WireBatch(batch))
    }

    public static func encode(_ context: WatchContext) throws -> Data {
        try roundTrip(WireWatchContext(context))
    }

    public static func encode(_ point: Point) throws -> Data {
        try roundTrip(WirePoint(point))
    }

    public static func decodePhoneContext(_ data: Data) throws -> PhoneContext {
        try decode(WirePhoneContext.self, data).value
    }

    public static func decodeBatch(_ data: Data) throws -> WatchBatch {
        try decode(WireBatch.self, data).value
    }

    public static func decodeWatchContext(_ data: Data) throws -> WatchContext {
        try decode(WireWatchContext.self, data).value
    }

    public static func decodePoint(_ data: Data) throws -> Point {
        try decode(WirePoint.self, data).value
    }

    /// The WatchConnectivity dictionary for a body.
    public static func envelope(_ body: Data) -> [String: Any] { [payloadKey: body] }

    /// The body inside a WatchConnectivity dictionary.
    public static func body(of dictionary: [String: Any]) throws -> Data {
        guard dictionary.count == 1, let data = dictionary[payloadKey] as? Data else {
            throw WatchPayloadError("dictionary is not a single \(payloadKey) Data member")
        }
        return data
    }

    /// The Watch can stamp envelopes with its own clock and include a point count on a context.
    public static func body(ofWatchTraffic dictionary: [String: Any]) throws -> Data {
        var bodyEnvelope = dictionary
        bodyEnvelope.removeValue(forKey: WatchErase.sentAtKey)
        bodyEnvelope.removeValue(forKey: WatchContext.waitingPointsKey)
        return try body(of: bodyEnvelope)
    }

    public static func watchReport(_ dictionary: [String: Any]) throws -> WatchContext {
        var context = try decodeWatchContext(body(ofWatchTraffic: dictionary))
        if let count = dictionary[WatchContext.waitingPointsKey] as? Int, count >= 0 {
            context.waitingPoints = count
        }
        return context
    }

    // MARK: Private

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            // `JSONDecoder` keeps one value of a repeated member, which the member check below cannot see.
            do { try JSONMemberCheck.requireUnique(data) } catch { throw WatchPayloadError("\(error)") }
            return try JSONDecoder().decode(type, from: data)
        } catch let error as WatchPayloadError {
            throw error
        } catch {
            throw WatchPayloadError("\(error)")
        }
    }

    private static func roundTrip<T: Codable>(_ wire: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do { data = try encoder.encode(wire) } catch { throw WatchPayloadError("\(error)") }
        _ = try decode(T.self, data)
        return data
    }
}

// MARK: Wire forms

/// Lists every member name of a JSON object, so unknown and missing members can be refused.
private struct AnyKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private func requireMembers(_ decoder: any Decoder, _ names: Set<String>) throws -> KeyedDecodingContainer<AnyKey> {
    let container = try decoder.container(keyedBy: AnyKey.self)
    let present = Set(container.allKeys.map(\.stringValue))
    let unknown = present.subtracting(names).sorted()
    let missing = names.subtracting(present).sorted()
    guard unknown.isEmpty, missing.isEmpty else {
        throw WatchPayloadError("members: unknown \(unknown), missing \(missing) at \(decoder.codingPath.map(\.stringValue))")
    }
    return container
}

private func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    guard condition else { throw WatchPayloadError(message()) }
}

private func decodeUUID(_ c: KeyedDecodingContainer<AnyKey>, _ name: String) throws -> UUID {
    let text = try c.decode(String.self, forKey: AnyKey(name))
    guard let uuid = UUID(uuidString: text) else { throw WatchPayloadError("\(name) is not a UUID") }
    return uuid
}

private func decodeCount(
    _ c: KeyedDecodingContainer<AnyKey>, _ name: String, minimum: Int = 0, maximum: Int = .max
) throws -> Int {
    let value = try c.decode(Int.self, forKey: AnyKey(name))
    try check(value >= minimum, "\(name) below \(minimum)")
    try check(value <= maximum, "\(name) above \(maximum)")
    return value
}

private func decodeSchema(_ c: KeyedDecodingContainer<AnyKey>) throws {
    let schema = try c.decode(Int.self, forKey: AnyKey("schema"))
    try check(schema == Contract.watchContextSchema, "unsupported schema \(schema)")
}

/// `utc_timestamp` of defs.schema.json: `YYYY-MM-DDTHH:MM:SS[.f{1,3}]Z`.
enum UTCTimestamp {
    static func parse(_ text: String) -> Date? {
        let pattern = #/(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,3}))?Z/#
        guard let m = text.wholeMatch(of: pattern) else { return nil }
        var parts = DateComponents()
        parts.year = Int(m.output.1)
        parts.month = Int(m.output.2)
        parts.day = Int(m.output.3)
        parts.hour = Int(m.output.4)
        parts.minute = Int(m.output.5)
        parts.second = Int(m.output.6)
        let calendar = utcCalendar
        guard parts.isValidDate(in: calendar), let whole = calendar.date(from: parts) else { return nil }
        var millis: Int64 = 0
        if let fraction = m.output.7 {
            millis = Int64(fraction.padding(toLength: 3, withPad: "0", startingAt: 0)) ?? 0
        }
        // Int64: Int is 32 bits on the watch (arm64_32), and epoch milliseconds do not fit in it.
        let ms = Int64(whole.timeIntervalSince1970.rounded()) * 1000 + millis
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    static func format(_ date: Date) -> String {
        let totalMillis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let seconds = Int64((Double(totalMillis) / 1000).rounded(.down))
        let millis = Int(totalMillis - seconds * 1000)
        let c = utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: Double(seconds)))
        var text = String(
            format: "%04d-%02d-%02dT%02d:%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0,
            c.second ?? 0)
        if millis != 0 { text += String(format: ".%03d", millis) }
        return text + "Z"
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
}

private struct WirePoint: Codable {
    static let members: Set<String> = [
        "timestamp", "utc_offset_min", "lat", "lon", "altitude", "horizontal_accuracy", "speed", "course", "source",
        "event", "synthetic", "break_before", "keep"
    ]
    var value: Point

    init(_ value: Point) { self.value = value }

    init(from decoder: any Decoder) throws {
        let c = try requireMembers(decoder, Self.members)
        let stamp = try c.decode(String.self, forKey: AnyKey("timestamp"))
        try check(UTCTimestamp.parse(stamp) != nil, "timestamp \(stamp) is not UTC with at most milliseconds")
        let point = try Point(from: decoder)
        try check(point.hasDay, "local date of \(stamp) is outside years 1 to 9999")
        try check(point.horizontalAccuracy >= -1, "horizontal_accuracy below -1")
        try check(point.speed >= -1, "speed below -1")
        try check(point.course >= -1 && point.course < 360, "course out of range")
        value = point
    }

    func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
}

private struct WireCircle: Codable {
    var value: ZoneCircle

    init(_ value: ZoneCircle) { self.value = value }

    init(from decoder: any Decoder) throws {
        let c = try requireMembers(decoder, ["lat", "lon", "radius_m"])
        let lat = try c.decode(Double.self, forKey: AnyKey("lat"))
        let lon = try c.decode(Double.self, forKey: AnyKey("lon"))
        let radius = try c.decode(Double.self, forKey: AnyKey("radius_m"))
        try check((-90...90).contains(lat) && (-180...180).contains(lon), "zone centre out of range")
        try check(Contract.circleRadiusRange.contains(radius), "zone radius \(radius) out of range")
        value = ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: radius)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(value.centre.latitude, forKey: AnyKey("lat"))
        try c.encode(value.centre.longitude, forKey: AnyKey("lon"))
        try c.encode(value.radiusMetres, forKey: AnyKey("radius_m"))
    }
}

private struct WireAck: Codable {
    var value: WatchAck

    init(_ value: WatchAck) { self.value = value }

    init(from decoder: any Decoder) throws {
        let c = try requireMembers(decoder, ["install_id", "acked_seq"])
        value = WatchAck(installID: try decodeUUID(c, "install_id"), ackedSeq: try decodeCount(c, "acked_seq"))
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(value.installID.uuidString.lowercased(), forKey: AnyKey("install_id"))
        try c.encode(value.ackedSeq, forKey: AnyKey("acked_seq"))
    }
}

/// The interface 7 `mode` member (`a` zero touch, `b` one press). Only `a` is built; the member stays on the
/// wire so the contract schema is unchanged.
private enum WireMode: String, Codable { case a, b }

private struct WirePhoneContext: Codable {
    static let members: Set<String> = ["schema", "heartbeat_at", "zones", "mode", "stale_after_s", "config_version", "ack"]
    static let maxZones = 100
    var value: PhoneContext

    init(_ value: PhoneContext) { self.value = value }

    init(from decoder: any Decoder) throws {
        let c = try requireMembers(decoder, Self.members)
        try decodeSchema(c)
        let stamp = try c.decode(String.self, forKey: AnyKey("heartbeat_at"))
        guard let heartbeat = UTCTimestamp.parse(stamp) else { throw WatchPayloadError("heartbeat_at \(stamp) is not UTC") }
        let zones = try c.decode([WireCircle].self, forKey: AnyKey("zones")).map(\.value)
        try check(zones.count <= Self.maxZones, "more than \(Self.maxZones) zones")
        let stale = try c.decode(Int.self, forKey: AnyKey("stale_after_s"))
        try check((30...3600).contains(stale), "stale_after_s \(stale) out of range")
        let ack: WatchAck? = try c.decodeNil(forKey: AnyKey("ack")) ? nil : c.decode(WireAck.self, forKey: AnyKey("ack")).value
        // The wire keeps the interface 7 `mode` member: required on receipt, otherwise ignored.
        _ = try c.decode(WireMode.self, forKey: AnyKey("mode"))
        value = PhoneContext(
            heartbeatAt: heartbeat, zones: zones, staleAfterSeconds: stale, configVersion: try decodeCount(c, "config_version"), ack: ack)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(Contract.watchContextSchema, forKey: AnyKey("schema"))
        try c.encode(UTCTimestamp.format(value.heartbeatAt), forKey: AnyKey("heartbeat_at"))
        try c.encode(value.zones.map(WireCircle.init), forKey: AnyKey("zones"))
        try c.encode(WireMode.a, forKey: AnyKey("mode"))
        try c.encode(value.staleAfterSeconds, forKey: AnyKey("stale_after_s"))
        try c.encode(value.configVersion, forKey: AnyKey("config_version"))
        if let ack = value.ack { try c.encode(WireAck(ack), forKey: AnyKey("ack")) } else { try c.encodeNil(forKey: AnyKey("ack")) }
    }
}

private struct WireBatch: Codable {
    var value: WatchBatch

    init(_ value: WatchBatch) { self.value = value }

    init(from decoder: any Decoder) throws {
        let c = try requireMembers(decoder, ["install_id", "seq", "points"])
        let points = try c.decode([WirePoint].self, forKey: AnyKey("points")).map(\.value)
        try check(!points.isEmpty, "points is empty")
        try check(points.count <= Contract.maxWatchBatchPoints, "more than \(Contract.maxWatchBatchPoints) points")
        try check(points.allSatisfy { $0.source == .watch }, "a point's source is not watch")
        let seq = try decodeCount(c, "seq", minimum: 1, maximum: Contract.maxWatchSeq)
        value = WatchBatch(installID: try decodeUUID(c, "install_id"), seq: seq, points: points)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        try c.encode(value.installID.uuidString.lowercased(), forKey: AnyKey("install_id"))
        try c.encode(value.seq, forKey: AnyKey("seq"))
        try c.encode(value.points.map(WirePoint.init), forKey: AnyKey("points"))
    }
}

/// Schema 1 has no floor; schema 2 adds `acked_seq` (DEC-056). A context with `ackedSeq` encodes as schema 2,
/// one without as schema 1, so both round-trip.
private struct WireWatchContext: Codable {
    static let members: Set<String> = ["schema", "install_id", "watch_state", "last_seq"]
    var value: WatchContext

    init(_ value: WatchContext) { self.value = value }

    init(from decoder: any Decoder) throws {
        let schema = try decoder.container(keyedBy: AnyKey.self).decode(Int.self, forKey: AnyKey("schema"))
        let floor = schema == Contract.watchFloorContextSchema
        try check(floor || schema == Contract.watchContextSchema, "unsupported schema \(schema)")
        let c = try requireMembers(decoder, floor ? Self.members.union(["acked_seq"]) : Self.members)
        // Bounded, so a floor can never make the phone count past `Int.max` (a context is saved before it is applied).
        let lastSeq = try decodeCount(c, "last_seq", maximum: Contract.maxWatchSeq)
        let ackedSeq = floor ? try decodeCount(c, "acked_seq", maximum: Contract.maxWatchSeq) : nil
        try check((ackedSeq ?? 0) <= lastSeq, "acked_seq above last_seq")
        value = WatchContext(
            installID: try decodeUUID(c, "install_id"), state: try c.decode(WatchState.self, forKey: AnyKey("watch_state")),
            lastSeq: lastSeq, ackedSeq: ackedSeq)
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: AnyKey.self)
        let schema = value.ackedSeq == nil ? Contract.watchContextSchema : Contract.watchFloorContextSchema
        try c.encode(schema, forKey: AnyKey("schema"))
        try c.encode(value.installID.uuidString.lowercased(), forKey: AnyKey("install_id"))
        try c.encode(value.state, forKey: AnyKey("watch_state"))
        try c.encode(value.lastSeq, forKey: AnyKey("last_seq"))
        if let ackedSeq = value.ackedSeq { try c.encode(ackedSeq, forKey: AnyKey("acked_seq")) }
    }
}
