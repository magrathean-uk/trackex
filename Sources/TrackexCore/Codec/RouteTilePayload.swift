// Source: teslatlas-service (app/Tesatlas/Features/Trips/TesatlasVectorRouteOverlay.swift), AGPL-3.0-only.
// The i16 segment reading (RouteTileSegmentDecoder); the payload v1 header and directory checks are
// trackex's, after the hub's builder (hub/src/geo/tiles.rs).
import Foundation

/// One route tile of the all-time map, `GET /v1/tiles/{z}/{x}/{y}`: Web Mercator, 512 pixels a side.
/// `Int32` throughout, so the key means the same on the 32-bit watch.
public struct RouteTileKey: Sendable, Hashable, Comparable, CustomStringConvertible {
    public static let minZoom: Int32 = 2
    public static let maxZoom: Int32 = 16

    public let z: Int32
    public let x: Int32
    public let y: Int32

    /// Nil outside the hub's range (z 2...16, x and y 0..<2^z).
    public init?(z: Int32, x: Int32, y: Int32) {
        guard (Self.minZoom...Self.maxZoom).contains(z) else { return nil }
        let n = Int32(1) << z
        guard (0..<n).contains(x), (0..<n).contains(y) else { return nil }
        self.z = z
        self.x = x
        self.y = y
    }

    /// The tile `levels` zooms up that contains this one, or nil below `minZoom`.
    public func ancestor(levels: Int32) -> RouteTileKey? {
        guard levels >= 0 else { return nil }
        return RouteTileKey(z: z - levels, x: x >> levels, y: y >> levels)
    }

    /// The four tiles one zoom down that this one holds; empty at `maxZoom`.
    public var children: [RouteTileKey] {
        let offsets: [(Int32, Int32)] = [(0, 0), (1, 0), (0, 1), (1, 1)]
        return offsets.compactMap { dx, dy in RouteTileKey(z: z + 1, x: x * 2 + dx, y: y * 2 + dy) }
    }

    public var description: String { "\(z)/\(x)/\(y)" }

    public static func < (a: RouteTileKey, b: RouteTileKey) -> Bool {
        (a.z, a.x, a.y) < (b.z, b.x, b.y)
    }
}

/// A decoded tile: its segments as the payload carries them, kept as bytes so drawing reads them without
/// a copy. Payload v1 holds four little-endian `i16` per segment (x1, y1, x2, y2) in pixels of the tile;
/// payload v2 adds a `u16` index into `days`, a `u8` speed bin and a `u8` weight, 12 bytes a segment.
public struct RouteTile: Sendable, Hashable {
    public let key: RouteTileKey
    public let segments: Data
    /// The local days the segments refer to (payload v2), newest first; empty for v1.
    public let days: [LocalDay]
    /// Bytes per segment: 8 (v1) or 12 (v2).
    public let stride: Int

    /// A payload v1 tile.
    public init(key: RouteTileKey, segments: Data) {
        self.init(key: key, segments: segments, days: [], stride: RouteTilePayload.segmentBytes)
    }

    public init(key: RouteTileKey, segments: Data, days: [LocalDay], stride: Int) {
        self.key = key
        self.segments = segments
        self.days = days
        self.stride = stride
    }

    /// True when the segments carry a day, a speed bin and a weight (payload v2).
    public var hasDetail: Bool { stride == RouteTilePayload.segmentBytesV2 }

    public var segmentCount: Int { segments.count / stride }

    /// Bytes the tile holds in memory, the cache's cost.
    public var cost: Int { segments.count + days.count * MemoryLayout<LocalDay>.stride + 64 }

    /// True when the hub kept only its heaviest segments (the per-tile budget was reached), so lighter
    /// routes may be missing from this tile; the map draws a coarser tile there instead.
    public var isSaturated: Bool { segmentCount >= RouteTilePayload.segmentBudget }

    /// Segment `index` in tile pixels.
    public func segment(_ index: Int) -> RouteTileSegment {
        segments.withUnsafeBytes { raw in
            let offset = index * stride
            return RouteTileSegment(
                x1: RouteTilePayload.int16(raw, offset), y1: RouteTilePayload.int16(raw, offset + 2),
                x2: RouteTilePayload.int16(raw, offset + 4), y2: RouteTilePayload.int16(raw, offset + 6))
        }
    }

    /// The speed bin of segment `index` (`RouteTilePayload.speed(ofBin:)` reads it back in m/s), nil when
    /// unknown or v1.
    public func speedBin(_ index: Int) -> Int? {
        guard hasDetail else { return nil }
        let bin = segments[segments.startIndex + index * stride + 10]
        return bin == RouteTilePayload.noSpeed ? nil : Int(bin)
    }

    /// How many times the hub drew segment `index` (visits, 1 to 255, saturating); 1 for v1.
    public func weight(_ index: Int) -> Int {
        guard hasDetail else { return 1 }
        return max(1, Int(segments[segments.startIndex + index * stride + 11]))
    }

    /// The local day of segment `index` (the newest day that drew it), nil when unknown or v1.
    public func day(_ index: Int) -> LocalDay? {
        guard hasDetail else { return nil }
        let offset = segments.startIndex + index * stride + 8
        let value = Int(segments[offset]) | Int(segments[offset + 1]) << 8
        return value < days.count ? days[value] : nil
    }
}

/// One segment of a route tile, in pixels of its tile; endpoints may lie outside 0..<512.
public struct RouteTileSegment: Sendable, Hashable {
    public var x1: Int16
    public var y1: Int16
    public var x2: Int16
    public var y2: Int16

    public init(x1: Int16, y1: Int16, x2: Int16, y2: Int16) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
    }

    /// The payload bytes of `segments`, four little-endian `i16` each.
    public static func bytes(_ segments: [RouteTileSegment]) -> Data {
        var data = Data(capacity: segments.count * RouteTilePayload.segmentBytes)
        for s in segments {
            for v in [s.x1, s.y1, s.x2, s.y2] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        }
        return data
    }
}

public enum RouteTilePayloadError: Error, Sendable, Hashable {
    case truncated
    case unsupportedVersion(UInt32)
    case wrongTile
}

/// Payloads of `GET /v1/tiles` (docs/api/hub-v1.md), all little-endian. v1: `u32` format version (1),
/// `u32` tile count (0 or 1), then `u32` z, x, y, `u32` blob length and the blob of 8-byte segments. v2
/// (`?v=2`): version 2, tile count, z, x, y, `u32` day count and the days as 10 ASCII bytes
/// (`YYYY-MM-DD`), `u32` segment count and 12-byte segments (v1's four `i16`, a `u16` day index with
/// `FFFF` for none, a `u8` speed bin with `FF` for none, a `u8` weight of 1 to 255).
public enum RouteTilePayload {
    public static let formatVersion: UInt32 = 1
    /// The version the phone asks for; it still reads v1 from an older hub.
    public static let detailVersion: UInt32 = 2
    public static let tilePixels: Double = 512
    /// The hub's `MAX_SEGMENTS_PER_TILE`: a dense tile at it draws in about 100 ms (docs/perf/v11-bench.md).
    public static let segmentBudget = 16_384
    /// The longest payload the phone accepts: 65,536 segments at 12 bytes (an older v1.1 hub's cap) and
    /// 65,535 days at 10, with headers, rounded up to 4 MB.
    public static let maxPayloadBytes = 4 * 1_048_576
    static let segmentBytes = 8
    static let segmentBytesV2 = 12
    static let headerBytes = 8
    static let directoryBytes = 16
    static let dayBytes = 10
    static let noDay: UInt16 = 0xFFFF
    static let noSpeed: UInt8 = 0xFF
    /// The hub's `MAX_SPEED_BIN`: bins are 0 to `maxSpeedBin`.
    public static let maxSpeedBin = 239
    /// The hub's `SPEED_BIN_BASE` (m/s at the top of bin 0) and `SPEED_BINS_PER_DOUBLING`.
    static let speedBinBase = 0.25
    static let speedBinsPerDoubling = 16.0

    /// The hub's `speed_bin`: `floor(16 * log2(v / 0.25))` clamped to 0...`maxSpeedBin`, nil when unknown
    /// or negative. Mirrored by a contract table in both test suites.
    public static func speedBin(metresPerSecond v: Double?) -> Int? {
        guard let v, v >= 0 else { return nil }
        if v <= speedBinBase { return 0 }
        let bin = (speedBinsPerDoubling * log2(v / speedBinBase)).rounded(.down)
        return bin >= Double(maxSpeedBin) ? maxSpeedBin : Int(bin)
    }

    /// The hub's `speed_of_bin`: the speed (m/s) in the geometric middle of `bin`, nil outside 0...`maxSpeedBin`.
    public static func speed(ofBin bin: Int) -> Double? {
        guard (0...maxSpeedBin).contains(bin) else { return nil }
        return speedBinBase * exp2((Double(bin) + 0.5) / speedBinsPerDoubling)
    }

    /// The tile `key` from `payload`; an empty tile (count 0) has no segments. A payload for another
    /// tile, a later format, a blob that is not whole segments or bytes past the end are refused.
    public static func decode(_ payload: Data, for key: RouteTileKey) throws -> RouteTile {
        try payload.withUnsafeBytes { raw in
            guard raw.count >= headerBytes else { throw RouteTilePayloadError.truncated }
            let version = uint32(raw, 0)
            if version == detailVersion { return try decodeV2(raw, for: key) }
            guard version == formatVersion else { throw RouteTilePayloadError.unsupportedVersion(version) }
            let count = uint32(raw, 4)
            if count == 0 {
                guard raw.count == headerBytes else { throw RouteTilePayloadError.truncated }
                return RouteTile(key: key, segments: Data())
            }
            guard count == 1, raw.count >= headerBytes + directoryBytes else { throw RouteTilePayloadError.truncated }
            guard uint32(raw, 8) == UInt32(key.z), uint32(raw, 12) == UInt32(key.x), uint32(raw, 16) == UInt32(key.y)
            else { throw RouteTilePayloadError.wrongTile }
            // UInt64 throughout: `Int` is 32 bits on the watch, and an announced length past it must be refused, not trapped on.
            let length = UInt64(uint32(raw, 20))
            let start = headerBytes + directoryBytes
            guard length % UInt64(segmentBytes) == 0, UInt64(raw.count - start) == length else {
                throw RouteTilePayloadError.truncated
            }
            return RouteTile(key: key, segments: Data(UnsafeRawBufferPointer(rebasing: raw[start...])))
        }
    }

    /// Payload v2: a day index past the list (other than `FFFF`), a speed bin past `maxSpeedBin` (other than
    /// `FF`), a zero weight or a day that is not a date are refused like a short payload.
    private static func decodeV2(_ raw: UnsafeRawBufferPointer, for key: RouteTileKey) throws -> RouteTile {
        let count = uint32(raw, 4)
        if count == 0 {
            guard raw.count == headerBytes else { throw RouteTilePayloadError.truncated }
            return RouteTile(key: key, segments: Data(), days: [], stride: segmentBytesV2)
        }
        guard count == 1, raw.count >= headerBytes + 16 else { throw RouteTilePayloadError.truncated }
        guard uint32(raw, 8) == UInt32(key.z), uint32(raw, 12) == UInt32(key.x), uint32(raw, 16) == UInt32(key.y)
        else { throw RouteTilePayloadError.wrongTile }
        let announcedDays = UInt64(uint32(raw, 20))
        // At most 65,535 days: indices 0 to FFFE, with FFFF for none. Checked as UInt64 before any `Int`, so a count
        // past the platform's `Int` (32 bits on the watch) is refused, never trapped on.
        guard announcedDays <= UInt64(noDay), raw.count >= 24 + Int(announcedDays) * dayBytes + 4 else {
            throw RouteTilePayloadError.truncated
        }
        let dayCount = Int(announcedDays)
        var days: [LocalDay] = []
        days.reserveCapacity(dayCount)
        var offset = 24
        for _ in 0..<dayCount {
            guard let text = String(bytes: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + dayBytes)]), encoding: .ascii),
                  let day = LocalDay(text) else { throw RouteTilePayloadError.truncated }
            days.append(day)
            offset += dayBytes
        }
        let announcedSegments = UInt64(uint32(raw, offset))
        offset += 4
        // The product of a 32-bit count and 12 fits UInt64; once it equals the bytes left the count fits `Int`.
        guard UInt64(raw.count - offset) == announcedSegments * UInt64(segmentBytesV2) else { throw RouteTilePayloadError.truncated }
        let segmentCount = Int(announcedSegments)
        for index in 0..<segmentCount {
            let at = offset + index * segmentBytesV2
            let day = UInt16(raw[at + 8]) | UInt16(raw[at + 9]) << 8
            let bin = raw[at + 10]
            guard day == noDay || Int(day) < dayCount, bin == noSpeed || Int(bin) <= maxSpeedBin, raw[at + 11] != 0
            else { throw RouteTilePayloadError.truncated }
        }
        return RouteTile(
            key: key, segments: Data(UnsafeRawBufferPointer(rebasing: raw[offset...])), days: days, stride: segmentBytesV2)
    }

    static func uint32(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(raw[offset]) | UInt32(raw[offset + 1]) << 8 | UInt32(raw[offset + 2]) << 16 | UInt32(raw[offset + 3]) << 24
    }

    static func int16(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> Int16 {
        Int16(bitPattern: UInt16(raw[offset]) | UInt16(raw[offset + 1]) << 8)
    }
}
