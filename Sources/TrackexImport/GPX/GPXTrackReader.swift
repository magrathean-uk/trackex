import Foundation

/// Reads the track points of a GPX file in one streaming pass, keeping only the open elements and the fixes.
///
/// An element in a GPX namespace goes by its local name and any other by its name as written, so a prefixed file
/// reads like an unprefixed one. Points count only at root, `trk`, `trkseg`, `trkpt`. A file with a document type
/// declaration, too deep a nesting, too long a value or too long a namespace name is refused.
enum GPXTrackReader {
    /// tracks, then segments, then fixes. `positionless` counts the points dropped because they have no
    /// latitude or longitude.
    static func read(_ file: Data) throws -> (tracks: [[[GPXFix]]], positionless: Int) {
        // XMLParser reports no bare document type declaration, so it is looked for before parsing.
        guard !GPXPrologue.declaresDocumentType(file) else { throw GPXImportError.notGPX }
        let delegate = GPXStreamDelegate()
        let parser = XMLParser(data: file)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let parsed = parser.parse()
        if let failure = delegate.failure { throw failure }
        guard parsed else { throw GPXImportError.notGPX }
        return (delegate.tracks, delegate.positionless)
    }
}

extension GPXTime {
    /// The reading for text that `parseChecked` refuses: `year-month-dayThour:minute:second`, taken as UTC, whatever
    /// follows the seconds. Each number may have leading whitespace and has at most nine digits; a field past its
    /// range rolls over into the next, as on a calendar. Anything else, a negative number included, is nil.
    static func lenient(_ text: String) -> Date? {
        var rest = Substring(text).utf8
        var fields: [Int] = []
        for separator in ["", "-", "-", "T", ":", ":"] {
            if let expected = separator.utf8.first {
                guard rest.popFirst() == expected else { return nil }
            }
            guard let value = wholeNumber(&rest) else { return nil }
            fields.append(value)
        }
        // Months count from year zero, so month 0 and month 13 land in the neighbouring years.
        let months = fields[0] * 12 + fields[1] - 1
        let year = (months >= 0 ? months : months - 11) / 12
        let day = days(fromCivil: year, months - year * 12 + 1, 1) + fields[2] - 1
        let seconds = day * 86_400 + fields[3] * 3600 + fields[4] * 60 + fields[5]
        return Date(timeIntervalSince1970: Double(seconds))
    }

    /// Leading whitespace, an optional `+`, then one to nine digits, consumed from `rest`.
    private static func wholeNumber(_ rest: inout Substring.UTF8View) -> Int? {
        while let c = rest.first, c == 32 || (9...13).contains(c) { rest.removeFirst() }
        if rest.first == UInt8(ascii: "+") { rest.removeFirst() }
        var value = 0
        var count = 0
        while let c = rest.first, (48...57).contains(c) {
            count += 1
            guard count <= 9 else { return nil }
            value = value * 10 + Int(c - 48)
            rest.removeFirst()
        }
        return count > 0 ? value : nil
    }
}

/// Looks for `<!DOCTYPE` before the root element, in UTF-8 and other 8-bit encodings, UTF-16 and UTF-32.
/// It reads code units in place and passes over processing instructions and comments, so the word inside one of
/// those is not a declaration; nothing after the first other markup is looked at.
private enum GPXPrologue {
    private struct Units {
        let bytes: UnsafeRawBufferPointer
        let width: Int
        let bigEndian: Bool

        /// The code unit at `index`, or nil past the end.
        subscript(index: Int) -> UInt32? {
            let start = index * width
            guard start + width <= bytes.count else { return nil }
            var unit: UInt32 = 0
            for i in 0..<width {
                unit = unit << 8 | UInt32(bytes[start + (bigEndian ? i : width - 1 - i)])
            }
            return unit
        }

        func matches(_ text: StaticString, at index: Int) -> Bool {
            text.withUTF8Buffer { expected in
                expected.indices.allSatisfy { self[index + $0] == UInt32(expected[$0]) }
            }
        }

        /// The index after the next `end` at or after `index`, or nil when there is none.
        func after(_ end: StaticString, from index: Int) -> Int? {
            var i = index
            while self[i] != nil {
                if matches(end, at: i) { return i + end.utf8CodeUnitCount }
                i += 1
            }
            return nil
        }
    }

    static func declaresDocumentType(_ file: Data) -> Bool {
        file.withUnsafeBytes { bytes in
            let units = Self.units(of: bytes)
            var i = 0
            if units.width == 1, units[0] == 0xEF, units[1] == 0xBB, units[2] == 0xBF { i = 3 }
            if units.width > 1, units[0] == 0xFEFF { i = 1 }
            while let unit = units[i] {
                if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                    i += 1
                } else if units.matches("<?", at: i), let next = units.after("?>", from: i + 2) {
                    i = next
                } else if units.matches("<!--", at: i), let next = units.after("-->", from: i + 4) {
                    i = next
                } else {
                    return units.matches("<!DOCTYPE", at: i)
                }
            }
            return false
        }
    }

    /// The code unit size and byte order, from a byte order mark or the zero bytes around the first character.
    private static func units(of bytes: UnsafeRawBufferPointer) -> Units {
        let b: [UInt8] = (0..<4).map { $0 < bytes.count ? bytes[$0] : 0xFF }
        let littleMark = b[0] == 0xFF && b[1] == 0xFE
        let width: Int
        let bigEndian: Bool
        if b[0] == 0 && b[1] == 0 {
            (width, bigEndian) = (4, true)
        } else if b[2] == 0 && b[3] == 0 && (b[1] == 0 || littleMark) {
            (width, bigEndian) = (4, false)
        } else if b[0] == 0 || (b[0] == 0xFE && b[1] == 0xFF) {
            (width, bigEndian) = (2, true)
        } else if b[1] == 0 || littleMark {
            (width, bigEndian) = (2, false)
        } else {
            (width, bigEndian) = (1, true)
        }
        return Units(bytes: bytes, width: width, bigEndian: bigEndian)
    }
}

/// What an open element is to the reader.
private enum Role {
    case ignored, root, track, segment, point
    case time, elevation, speed, course
    /// A point's `extensions` child, and an element further down it that is only passed through.
    case extensions, inner
    case offset
    /// A speed or course inside `extensions`, with the number of its start tag among such candidates.
    case extensionSpeed(Int), extensionCourse(Int)

    /// Whether the element's own text is read.
    var collects: Bool {
        switch self {
        case .time, .elevation, .speed, .course, .offset, .extensionSpeed, .extensionCourse: true
        case .ignored, .root, .track, .segment, .point, .extensions, .inner: false
        }
    }
}

/// The point being read.
private struct OpenPoint {
    var latitude = 0.0
    var longitude = 0.0
    var isGPX = true
    var elevation: Double?
    var time: String?
    var speed: Double?
    var course: Double?
    var utcOffsetMinutes: Int?
    /// The earliest numeric speed and course, by start tag, in the latest `extensions` child.
    var extensionSpeed: (order: Int, value: Double)?
    var extensionCourse: (order: Int, value: Double)?

    func fix(fromExtensions: Bool) -> GPXFix {
        var date: Date?
        var inRange: Bool?
        if let text = time, !text.isEmpty {
            if let exact = GPXTime.parseChecked(text) {
                (date, inRange) = (exact.date, exact.inRange)
            } else if let loose = GPXTime.lenient(text) {
                date = loose
            } else {
                // Unreadable is not missing: the importer skips and counts a time marked out of range.
                (date, inRange) = (Date(timeIntervalSince1970: 0), false)
            }
        }
        return GPXFix(
            latitude: latitude, longitude: longitude, elevation: elevation, time: date, timeInRange: inRange,
            speed: fromExtensions ? extensionSpeed?.value : speed,
            course: fromExtensions ? extensionCourse?.value : course, utcOffsetMinutes: utcOffsetMinutes)
    }
}

private final class GPXStreamDelegate: NSObject, XMLParserDelegate {
    private static let gpxNamespaces: Set = ["http://www.topografix.com/GPX/1/1", "http://www.topografix.com/GPX/1/0"]
    private static let maximumDepth = 100
    private static let maximumValueBytes = 100_000
    private static let maximumNamespaceBytes = 1_000
    /// The capture offsets a `trackex:offset` may restore, in whole minutes: -12:00 to +14:00, inside what every
    /// hub accepts. Anything else is ignored and the importer's offset applies.
    private static let offsetRange = -12 * 60...14 * 60

    private(set) var tracks: [[[GPXFix]]] = []
    private(set) var positionless = 0
    private(set) var failure: GPXImportError?
    private var open: [Role] = []
    /// The text so far of each open element that is read.
    private var texts: [String] = []
    private var segments: [[GPXFix]] = []
    private var fixes: [GPXFix] = []
    private var point = OpenPoint()
    /// GPX 1.1 keeps speed and course in `extensions`; any other file has them as children of the point.
    private var usesExtensions = false
    private var candidates = 0

    private func fail(_ error: GPXImportError, _ parser: XMLParser) {
        if failure == nil { failure = error }
        parser.abortParsing()
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        guard failure == nil else { return }
        guard open.count < Self.maximumDepth else { return fail(.notGPX, parser) }
        var role = Role.root
        if let parent = open.last {
            switch parent {
            case .root, .track, .segment:
                role = structureRole(in: parent, name, namespaceURI, qualifiedName, attributes)
            case .point:
                role = pointChildRole(name, namespaceURI, qualifiedName)
            case .extensions, .inner, .offset, .extensionSpeed, .extensionCourse:
                role = extensionRole(in: parent, name, namespaceURI, qualifiedName)
            case .ignored, .time, .elevation, .speed, .course:
                role = .ignored
            }
        } else {
            usesExtensions = attributes["version"] == "1.1"
        }
        if role.collects { texts.append("") }
        open.append(role)
    }

    /// The name an element is known by: the local one in a GPX namespace, else the one written.
    private func effectiveName(_ name: String, _ namespaceURI: String?, _ qualifiedName: String?) -> String {
        if Self.gpxNamespaces.contains(namespaceURI ?? "") { return name }
        guard let qualifiedName, !qualifiedName.isEmpty else { return name }
        return qualifiedName
    }

    private func isGPXElement(_ namespaceURI: String?) -> Bool {
        guard let namespaceURI, !namespaceURI.isEmpty else { return true }
        return Self.gpxNamespaces.contains(namespaceURI)
    }

    /// A child of the root, a track or a segment.
    private func structureRole(
        in parent: Role, _ name: String, _ namespaceURI: String?, _ qualifiedName: String?, _ attributes: [String: String]
    ) -> Role {
        let element = effectiveName(name, namespaceURI, qualifiedName)
        switch parent {
        case .root where element == "trk":
            segments = []
            return .track
        case .track where element == "trkseg":
            fixes = []
            return .segment
        case .segment where element == "trkpt":
            guard let latitude = attributes["lat"].flatMap(Double.init),
                let longitude = attributes["lon"].flatMap(Double.init)
            else {
                positionless += 1
                return .ignored
            }
            point = OpenPoint(latitude: latitude, longitude: longitude, isGPX: isGPXElement(namespaceURI))
            return .point
        default:
            return .ignored
        }
    }

    /// A GPX point takes only GPX children; a point of another namespace takes them from any.
    private func pointChildRole(_ name: String, _ namespaceURI: String?, _ qualifiedName: String?) -> Role {
        guard !point.isGPX || isGPXElement(namespaceURI) else { return .ignored }
        switch effectiveName(name, namespaceURI, qualifiedName) {
        case "time":
            point.time = nil
            return .time
        case "ele": return .elevation
        case "speed": return usesExtensions ? .ignored : .speed
        case "course": return usesExtensions ? .ignored : .course
        case "extensions":
            point.extensionSpeed = nil
            point.extensionCourse = nil
            return .extensions
        default: return .ignored
        }
    }

    /// An element anywhere below a point's `extensions`.
    private func extensionRole(in parent: Role, _ name: String, _ namespaceURI: String?, _ qualifiedName: String?) -> Role {
        if case .extensions = parent, point.isGPX, name == "offset", namespaceURI == GPXExporter.extensionNamespace {
            return .offset
        }
        guard usesExtensions else { return .ignored }
        let written = qualifiedName.flatMap { $0.isEmpty ? nil : $0 } ?? name
        if written == "speed" || written.hasSuffix(":speed") {
            candidates += 1
            return .extensionSpeed(candidates)
        }
        if written == "course" || written.hasSuffix(":course") {
            candidates += 1
            return .extensionCourse(candidates)
        }
        return .inner
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard failure == nil, let role = open.popLast() else { return }
        switch role {
        case .track: tracks.append(segments)
        case .segment: segments.append(fixes)
        case .point: fixes.append(point.fix(fromExtensions: usesExtensions))
        case .ignored, .root, .extensions, .inner: break
        case .time, .elevation, .speed, .course, .offset, .extensionSpeed, .extensionCourse:
            take(texts.removeLast(), as: role)
        }
    }

    /// Puts a finished value on the point; a later child replaces an earlier one, readable or not.
    private func take(_ text: String, as role: Role) {
        if case .time = role {
            point.time = text
            return
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch role {
        case .elevation: point.elevation = Double(value)
        case .speed: point.speed = Double(value)
        case .course: point.course = Double(value)
        case .offset:
            if let minutes = Int(value), Self.offsetRange.contains(minutes) { point.utcOffsetMinutes = minutes }
        case .extensionSpeed(let order): Self.keepEarliest(Double(value), order, in: &point.extensionSpeed)
        case .extensionCourse(let order): Self.keepEarliest(Double(value), order, in: &point.extensionCourse)
        default: break
        }
    }

    /// Text ends after the children do, so the start tag's number, not the order of ends, says which came first.
    private static func keepEarliest(_ number: Double?, _ order: Int, in kept: inout (order: Int, value: Double)?) {
        if let number, order < kept?.order ?? .max { kept = (order, number) }
    }

    /// Adds to the innermost value being read, within its limit.
    private func collect(_ string: String, _ parser: XMLParser) {
        let last = texts.count - 1
        texts[last] += string
        if texts[last].utf8.count > Self.maximumValueBytes { fail(.notGPX, parser) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard failure == nil, open.last?.collects == true else { return }
        collect(string, parser)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard failure == nil, open.last?.collects == true else { return }
        guard CDATABlock.count <= Self.maximumValueBytes, let string = String(bytes: CDATABlock, encoding: .utf8) else {
            return fail(.notGPX, parser)
        }
        collect(string, parser)
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        if namespaceURI.utf8.count > Self.maximumNamespaceBytes { fail(.namespacesTooLarge, parser) }
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        fail(.notGPX, parser)
    }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName: String, publicID: String?, systemID: String?) {
        fail(.notGPX, parser)
    }

    func parser(
        _ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?,
        systemID: String?, notationName: String?
    ) {
        fail(.notGPX, parser)
    }
}
