import Foundation
import TrackexCore

/// A body that does not match its schema in `docs/api/schemas/`.
public struct HubWireError: Error, Equatable, Sendable, CustomStringConvertible {
    public var description: String

    init(_ description: String) { self.description = description }
}

/// One JSON object checked like a schema with `additionalProperties: false`: every required member present,
/// no unknown member, and typed accessors that refuse the wrong JSON type (a boolean is never a number).
struct WireObject {
    static let finite: ClosedRange<Double> = -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude
    static let nonNegative: ClosedRange<Double> = 0...Double.greatestFiniteMagnitude

    let values: [String: Any]
    let context: String

    init(_ any: Any?, _ context: String, required: Set<String>, optional: Set<String> = []) throws {
        guard let values = any as? [String: Any] else { throw HubWireError("\(context) is not an object") }
        let missing = required.subtracting(values.keys)
        guard missing.isEmpty else { throw HubWireError("\(context) misses \(missing.sorted())") }
        let unknown = Set(values.keys).subtracting(required).subtracting(optional)
        guard unknown.isEmpty else { throw HubWireError("\(context) has unknown \(unknown.sorted())") }
        self.values = values
        self.context = context
    }

    static func parse(_ data: Data, _ context: String, required: Set<String>, optional: Set<String> = []) throws -> WireObject {
        let any: Any
        do { any = try JSONSerialization.jsonObject(with: data) } catch { throw HubWireError("\(context) is not JSON") }
        return try WireObject(any, context, required: required, optional: optional)
    }

    private func fail(_ key: String, _ why: String) -> HubWireError { HubWireError("\(context).\(key) \(why)") }

    func isNull(_ key: String) -> Bool { values[key] is NSNull }

    func string(_ key: String) throws -> String {
        guard let text = values[key] as? String else { throw fail(key, "is not a string") }
        return text
    }

    func string(_ key: String, pattern: String) throws -> String {
        let text = try string(key)
        guard text.range(of: pattern, options: .regularExpression) != nil else { throw fail(key, "does not match \(pattern)") }
        return text
    }

    func number(_ key: String, in range: ClosedRange<Double> = WireObject.finite) throws -> Double {
        guard let number = values[key] as? NSNumber, !WireObject.isBoolean(number) else { throw fail(key, "is not a number") }
        let value = number.doubleValue
        guard value.isFinite, range.contains(value) else { throw fail(key, "is out of range") }
        return value
    }

    func nullableNumber(_ key: String, in range: ClosedRange<Double> = WireObject.finite) throws -> Double? {
        isNull(key) ? nil : try number(key, in: range)
    }

    func integer(_ key: String, in range: ClosedRange<Int> = 0...Int.max) throws -> Int {
        let value = try number(key)
        guard value.rounded() == value, let int = Int(exactly: value), range.contains(int) else {
            throw fail(key, "is not an integer in \(range)")
        }
        return int
    }

    func bool(_ key: String) throws -> Bool {
        guard let number = values[key] as? NSNumber, WireObject.isBoolean(number) else { throw fail(key, "is not a boolean") }
        return number.boolValue
    }

    func array(_ key: String) throws -> [Any] {
        guard let array = values[key] as? [Any] else { throw fail(key, "is not an array") }
        return array
    }

    func utcDate(_ key: String) throws -> Date {
        guard let date = HubWire.utcDate(try string(key)) else { throw fail(key, "is not a UTC date-time") }
        return date
    }

    func day(_ key: String) throws -> LocalDay {
        guard let day = LocalDay(try string(key)) else { throw fail(key, "is not a calendar date") }
        return day
    }

    /// `defs.cursor`: null on the last page, otherwise 1 to 512 code points, as the schema counts them.
    func cursor(_ key: String = "cursor") throws -> String? {
        if isNull(key) { return nil }
        let text = try string(key)
        guard (1...512).contains(text.unicodeScalars.count) else { throw fail(key, "is not a cursor") }
        return text
    }

    func choice<T: RawRepresentable>(_ key: String, as type: T.Type) throws -> T where T.RawValue == String {
        guard let value = T(rawValue: try string(key)) else { throw fail(key, "is not a known value") }
        return value
    }

    static func isBoolean(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
}

/// Decoders for the hub replies of interfaces 4, 5 and 6, each checked against its schema.
enum HubWire {
    static let pinPattern = "^[0-9a-f]{64}$"
    static let codePattern = "^[A-Za-z0-9_-]{22,64}$"
    static let tokenPattern = "^[A-Za-z0-9_-]{32,128}$"
    static let errorCodePattern = "^[a-z_]{1,64}$"

    static func isPin(_ text: String) -> Bool { text.range(of: pinPattern, options: .regularExpression) != nil }

    /// `defs.utc_timestamp`: `YYYY-MM-DDTHH:MM:SS[.fff]Z`, at most millisecond precision.
    static func utcDate(_ text: String) -> Date? {
        let pattern = #"^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,3}))?Z$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let field: (Int) -> String? = { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
        let numbers = (1...6).compactMap { field($0).flatMap(Int.init) }
        guard numbers.count == 6, let day = LocalDay(year: numbers[0], month: numbers[1], day: numbers[2]),
              numbers[3] < 24, numbers[4] < 60, numbers[5] < 60 else { return nil }
        let fraction = field(7).map { $0.padding(toLength: 3, withPad: "0", startingAt: 0) }.flatMap(Int.init) ?? 0
        let seconds = daysFromCivil(day) * 86_400 + numbers[3] * 3600 + numbers[4] * 60 + numbers[5]
        return Date(timeIntervalSince1970: Double(seconds * 1000 + fraction) / 1000)
    }

    /// Days since 1970-01-01 of a proleptic Gregorian date (H. Hinnant's algorithm).
    static func daysFromCivil(_ day: LocalDay) -> Int {
        let year = day.month <= 2 ? day.year - 1 : day.year
        let era = (year >= 0 ? year : year - 399) / 400
        let yearOfEra = year - era * 400
        let shiftedMonth = day.month > 2 ? day.month - 3 : day.month + 9
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + day.day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// `pair-response.schema.json`, also the rotate reply.
    struct PairReply: Equatable {
        var deviceID: UUID
        var token: String
        var expiresAt: Date
        var atMaxLifetime: Bool
    }

    static func pairReply(_ data: Data) throws -> PairReply {
        let object = try WireObject.parse(data, "pair reply", required: ["device_id", "token", "expires_at"], optional: ["reason"])
        guard let deviceID = UUID(uuidString: try object.string("device_id")) else { throw HubWireError("device_id is not a UUID") }
        let atMaxLifetime = object.values["reason"] != nil
        if atMaxLifetime, try object.string("reason") != "max_lifetime" { throw HubWireError("reason is not max_lifetime") }
        return PairReply(deviceID: deviceID, token: try object.string("token", pattern: tokenPattern),
                         expiresAt: try object.utcDate("expires_at"), atMaxLifetime: atMaxLifetime)
    }

    /// `ingest-ok.schema.json`: exactly `{"result":"ok"}`.
    static func ingestOK(_ data: Data) throws {
        let object = try WireObject.parse(data, "ingest reply", required: ["result"])
        guard try object.string("result") == "ok" else { throw HubWireError("result is not ok") }
    }

    /// `deleted.schema.json`: `{"deleted": n}`.
    static func deleted(_ data: Data) throws -> Int {
        try WireObject.parse(data, "deleted reply", required: ["deleted"]).integer("deleted")
    }

    /// `delete-keys-reply.schema.json`: `{"deleted": n, "kept": m}`.
    static func deleteKeysReply(_ data: Data) throws -> DeleteKeysReply {
        let reply = try WireObject.parse(data, "delete-keys reply", required: ["deleted", "kept"])
        return DeleteKeysReply(deleted: try reply.integer("deleted"), kept: try reply.integer("kept"))
    }

    /// `error.schema.json`: the code and message of `{"error":{"code","message"}}`.
    static func errorEnvelope(_ data: Data) throws -> (code: String, message: String) {
        let outer = try WireObject.parse(data, "error reply", required: ["error"])
        let inner = try WireObject(outer.values["error"], "error", required: ["code", "message"])
        let message = try inner.string("message")
        guard message.unicodeScalars.count <= 1024 else { throw HubWireError("error.message is longer than 1024") }
        return (try inner.string("code", pattern: errorCodePattern), message)
    }

    /// `invitation.schema.json`. An object member named twice is refused: JSONSerialization keeps only one
    /// of the values, so the confirmation card could show a host other than the one some reader would take.
    static func invitation(_ data: Data) throws -> HubInvitation {
        guard !JSONMembers.hasDuplicate(data) else { throw HubWireError("invitation repeats a member") }
        let object = try WireObject.parse(data, "invitation", required: ["hub_url", "tls_pin", "code", "expires_at"])
        let text = try object.string("hub_url", pattern: "^https://")
        guard let url = URL(string: text), url.host() != nil else { throw HubWireError("hub_url is not a URL") }
        return HubInvitation(hubURL: url, tlsPin: try object.string("tls_pin", pattern: pinPattern),
                             code: try object.string("code", pattern: codePattern), expiresAt: try object.utcDate("expires_at"))
    }
}

extension HubInvitation {
    /// Parses the JSON line `trackex-hub invite` prints (`invitation.schema.json`).
    public init(invitationJSON data: Data) throws {
        self = try HubWire.invitation(data)
    }
}

/// Finds an object member named twice anywhere in a JSON text (names compared after unescaping). Only the
/// structure is followed here; whether the text is valid JSON is left to `JSONSerialization`.
struct JSONMembers {
    /// One open object (its names so far, and whether a name comes next) or array (nil).
    private var stack: [(names: Set<String>, expectingName: Bool)?] = []
    private let bytes: [UInt8]

    private init(_ data: Data) { bytes = [UInt8](data) }

    static func hasDuplicate(_ data: Data) -> Bool {
        var scanner = JSONMembers(data)
        return scanner.findDuplicate()
    }

    private mutating func findDuplicate() -> Bool {
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "{"): stack.append((names: [], expectingName: true))
            case UInt8(ascii: "["): stack.append(nil)
            case UInt8(ascii: "}"), UInt8(ascii: "]"): _ = stack.popLast()
            case UInt8(ascii: ","): setExpectingName(true)
            case UInt8(ascii: ":"): setExpectingName(false)
            case UInt8(ascii: "\""):
                guard let end = stringEnd(from: index) else { return false }
                if noteName(Data(bytes[index...end])) { return true }
                index = end
            default: break
            }
            index += 1
        }
        return false
    }

    private mutating func setExpectingName(_ expecting: Bool) {
        guard let top = stack.last, let object = top else { return }
        stack[stack.count - 1] = (names: object.names, expectingName: expecting)
    }

    /// The index of the quote closing the string that opens at `start`.
    private func stringEnd(from start: Int) -> Int? {
        var index = start + 1
        while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
            index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1
        }
        return index < bytes.count ? index : nil
    }

    /// Records `raw` (a quoted string) when it is a member name; true when the object already had it.
    private mutating func noteName(_ raw: Data) -> Bool {
        guard let top = stack.last, let object = top, object.expectingName else { return false }
        guard let name = (try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)) as? String else {
            return false
        }
        var names = object.names
        guard names.insert(name).inserted else { return true }
        stack[stack.count - 1] = (names: names, expectingName: false)
        return false
    }
}
