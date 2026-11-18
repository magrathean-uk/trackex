import Foundation

/// Failures of a Timeline file read.
public enum TimelineImportError: Error, Sendable, Equatable, LocalizedError {
    /// The file is not a Timeline export or is not valid JSON; `offset` is the byte position.
    case malformed(String)
    /// The file ended inside a value.
    case truncated
    /// The top level holds neither `locations` nor `semanticSegments` nor an array of segments.
    case noTimelineData

    public var errorDescription: String? {
        switch self {
        case .malformed:
            "This file is damaged or is not a Google Timeline file."
        case .truncated:
            "This file ends too early. It may not have finished copying or downloading, so export it again."
        case .noTimelineData:
            "This file has no location history in it. Choose Records.json from your Google Takeout, "
                + "or the Timeline export from your phone."
        }
    }
}

/// A pull parser over a Timeline JSON file. It reads fixed-size chunks and returns the bytes of one
/// array element at a time, so memory is bounded by the largest element, not the file. Top-level
/// members other than `locations` and `semanticSegments` (for example `rawSignals`) are skipped
/// without being kept.
struct TimelineJSONStream {
    enum Section: Sendable, Equatable {
        case locations
        case semanticSegments
        /// An export that is a bare array of segments.
        case topLevelArray
    }

    private enum Phase {
        case start
        case objectKeys(first: Bool)
        case inArray(Section, first: Bool, inObject: Bool)
        case done
    }

    static let defaultChunkSize = 1 << 20

    private let chunkSize: Int
    private let handle: FileHandle
    private var buffer: [UInt8] = []
    private var index = 0
    private var consumed = 0
    private var phase = Phase.start
    private(set) var foundSection = false

    init(handle: FileHandle, chunkSize: Int = defaultChunkSize) {
        self.handle = handle
        self.chunkSize = max(1, chunkSize)
    }

    /// The next element and the section it belongs to; nil at the end of the document.
    mutating func next() throws -> (Section, Data)? {
        while true {
            switch phase {
            case .start: try startStep()
            case .objectKeys(let first): try keysStep(first: first)
            case .inArray(let section, let first, let inObject):
                if let element = try arrayStep(section, first: first, inObject: inObject) { return (section, element) }
            case .done: return nil
            }
        }
    }

    private mutating func startStep() throws {
        guard let byte = try skipWhitespace() else { throw TimelineImportError.truncated }
        if byte == UInt8(ascii: "[") {
            index += 1
            foundSection = true
            phase = .inArray(.topLevelArray, first: true, inObject: false)
        } else if byte == UInt8(ascii: "{") {
            index += 1
            phase = .objectKeys(first: true)
        } else {
            throw malformed("expected an object or array")
        }
    }

    /// Reads the separator before a member or element and returns the byte that follows; nil when
    /// `close` ends the container instead.
    private mutating func separator(first: Bool, close: UInt8) throws -> UInt8? {
        guard var byte = try skipWhitespace() else { throw TimelineImportError.truncated }
        if byte == close {
            index += 1
            return nil
        }
        if !first {
            guard byte == UInt8(ascii: ",") else { throw malformed("expected , or closing bracket") }
            index += 1
            guard let again = try skipWhitespace() else { throw TimelineImportError.truncated }
            byte = again
        }
        return byte
    }

    private mutating func keysStep(first: Bool) throws {
        guard let byte = try separator(first: first, close: UInt8(ascii: "}")) else {
            phase = .done
            return
        }
        guard byte == UInt8(ascii: "\"") else { throw malformed("expected a member name") }
        let keyBytes = try scanValue(capture: true)
        guard let key = try? JSONDecoder().decode(String.self, from: keyBytes) else { throw malformed("bad member name") }
        guard try skipWhitespace() == UInt8(ascii: ":") else { throw malformed("expected :") }
        index += 1
        guard let valueStart = try skipWhitespace() else { throw TimelineImportError.truncated }
        if valueStart == UInt8(ascii: "["), key == "locations" || key == "semanticSegments" {
            index += 1
            foundSection = true
            phase = .inArray(key == "locations" ? .locations : .semanticSegments, first: true, inObject: true)
        } else {
            _ = try scanValue(capture: false)
            phase = .objectKeys(first: false)
        }
    }

    private mutating func arrayStep(_ section: Section, first: Bool, inObject: Bool) throws -> Data? {
        guard try separator(first: first, close: UInt8(ascii: "]")) != nil else {
            phase = inObject ? .objectKeys(first: false) : .done
            return nil
        }
        let element = try scanValue(capture: true)
        phase = .inArray(section, first: false, inObject: inObject)
        return element
    }

    // MARK: Bytes

    private func malformed(_ message: String) -> TimelineImportError {
        .malformed("\(message) at byte \(consumed + index)")
    }

    private mutating func refill() throws -> Bool {
        consumed += buffer.count
        // The pool matters: callers are async, where the bridged read buffer would otherwise pile up.
        buffer = try autoreleasepool { [UInt8](try handle.read(upToCount: chunkSize) ?? Data()) }
        index = 0
        return !buffer.isEmpty
    }

    /// The next non-whitespace byte, left unconsumed; nil at the end of the file.
    private mutating func skipWhitespace() throws -> UInt8? {
        while true {
            if index >= buffer.count, try !refill() { return nil }
            while index < buffer.count {
                let byte = buffer[index]
                if byte != 0x20, byte != 0x0A, byte != 0x0D, byte != 0x09 { return byte }
                index += 1
            }
        }
    }

    /// Consumes one JSON value, returning its bytes when `capture` is set. The value must start at
    /// the current byte; structure is tracked only (strings and escapes, bracket depth), not validated.
    private mutating func scanValue(capture: Bool) throws -> Data {
        var out = Data()
        guard let first = try skipWhitespace() else { throw TimelineImportError.truncated }
        guard var scan = ValueScan(first: first) else { throw malformed("unexpected byte") }
        while !scan.finished {
            if index >= buffer.count, try !refill() { throw TimelineImportError.truncated }
            let start = index
            buffer.withUnsafeBufferPointer { p in
                index = scan.consume(p, from: index)
                if capture { out.append(contentsOf: UnsafeBufferPointer(rebasing: p[start..<index])) }
            }
        }
        return out
    }
}

/// The byte-level state of one value being skipped or captured.
private struct ValueScan {
    enum Mode { case container, string, primitive }

    let mode: Mode
    var depth = 0
    var inString = false
    var escaped = false
    var begun = false
    var finished = false

    init?(first: UInt8) {
        switch first {
        case UInt8(ascii: "{"), UInt8(ascii: "["): mode = .container
        case UInt8(ascii: "\""): mode = .string
        case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "t"), UInt8(ascii: "f"),
             UInt8(ascii: "n"):
            mode = .primitive
        default: return nil
        }
    }

    /// Consumes bytes from `start` until the value ends or the buffer does; returns the new index.
    mutating func consume(_ p: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var i = start
        while i < p.count {
            let b = p[i]
            switch mode {
            case .container: step(container: b)
            case .string: step(string: b)
            case .primitive:
                if b == 0x2C || b == 0x5D || b == 0x7D || b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                    finished = true
                    return i
                }
            }
            i += 1
            if finished { return i }
        }
        return i
    }

    private mutating func step(container b: UInt8) {
        if inString {
            if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 { inString = false }
        } else if b == 0x22 {
            inString = true
        } else if b == 0x7B || b == 0x5B {
            depth += 1
        } else if b == 0x7D || b == 0x5D {
            depth -= 1
            finished = depth == 0
        }
    }

    private mutating func step(string b: UInt8) {
        if !begun { begun = true } else if escaped { escaped = false } else if b == 0x5C { escaped = true } else if b == 0x22 {
            finished = true
        }
    }
}
