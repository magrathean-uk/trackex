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

    public var description: String { "\(z)/\(x)/\(y)" }

    public static func < (a: RouteTileKey, b: RouteTileKey) -> Bool {
        (a.z, a.x, a.y) < (b.z, b.x, b.y)
    }
}

/// A decoded tile: its segments as the payload carries them, four little-endian `i16` each
/// (x1, y1, x2, y2) in pixels of the tile, kept as bytes so drawing reads them without a copy.
public struct RouteTile: Sendable, Hashable {
    public let key: RouteTileKey
    public let segments: Data

    public init(key: RouteTileKey, segments: Data) {
        self.key = key
        self.segments = segments
    }

    public var segmentCount: Int { segments.count / RouteTilePayload.segmentBytes }

    /// Bytes the tile holds in memory, the cache's cost.
    public var cost: Int { segments.count + 64 }

    /// True when the hub kept only its heaviest segments (the per-tile budget was reached), so lighter
    /// routes may be missing from this tile; the map draws a coarser tile there instead.
    public var isSaturated: Bool { segmentCount >= RouteTilePayload.segmentBudget }

    /// Segment `index` in tile pixels.
    public func segment(_ index: Int) -> RouteTileSegment {
        segments.withUnsafeBytes { raw in
            let offset = index * RouteTilePayload.segmentBytes
            return RouteTileSegment(
                x1: RouteTilePayload.int16(raw, offset), y1: RouteTilePayload.int16(raw, offset + 2),
                x2: RouteTilePayload.int16(raw, offset + 4), y2: RouteTilePayload.int16(raw, offset + 6))
        }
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

/// Payload v1 of `GET /v1/tiles` (docs/api/hub-v1.md): `u32` format version (1), `u32` tile count (0 or
/// 1), then per tile `u32` z, x, y, `u32` blob length and the blob of segments. All little-endian.
public enum RouteTilePayload {
    public static let formatVersion: UInt32 = 1
    public static let tilePixels: Double = 512
    /// The hub's `MAX_SEGMENTS_PER_TILE`.
    public static let segmentBudget = 200_000
    static let segmentBytes = 8
    static let headerBytes = 8
    static let directoryBytes = 16

    /// The tile `key` from `payload`; an empty tile (count 0) has no segments. A payload for another
    /// tile, a later format, a blob that is not whole segments or bytes past the end are refused.
    public static func decode(_ payload: Data, for key: RouteTileKey) throws -> RouteTile {
        try payload.withUnsafeBytes { raw in
            guard raw.count >= headerBytes else { throw RouteTilePayloadError.truncated }
            let version = uint32(raw, 0)
            guard version == formatVersion else { throw RouteTilePayloadError.unsupportedVersion(version) }
            let count = uint32(raw, 4)
            if count == 0 {
                guard raw.count == headerBytes else { throw RouteTilePayloadError.truncated }
                return RouteTile(key: key, segments: Data())
            }
            guard count == 1, raw.count >= headerBytes + directoryBytes else { throw RouteTilePayloadError.truncated }
            guard uint32(raw, 8) == UInt32(key.z), uint32(raw, 12) == UInt32(key.x), uint32(raw, 16) == UInt32(key.y)
            else { throw RouteTilePayloadError.wrongTile }
            let length = Int(uint32(raw, 20))
            let start = headerBytes + directoryBytes
            guard length % segmentBytes == 0, raw.count - start == length else { throw RouteTilePayloadError.truncated }
            return RouteTile(key: key, segments: Data(UnsafeRawBufferPointer(rebasing: raw[start...])))
        }
    }

    static func uint32(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        UInt32(raw[offset]) | UInt32(raw[offset + 1]) << 8 | UInt32(raw[offset + 2]) << 16 | UInt32(raw[offset + 3]) << 24
    }

    static func int16(_ raw: UnsafeRawBufferPointer, _ offset: Int) -> Int16 {
        Int16(bitPattern: UInt16(raw[offset]) | UInt16(raw[offset + 1]) << 8)
    }
}
