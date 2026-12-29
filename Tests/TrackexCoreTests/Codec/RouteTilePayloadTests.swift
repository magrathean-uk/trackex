import Foundation
import Testing
@testable import TrackexCore

/// Payload v1 of `GET /v1/tiles`, against a payload the hub's builder made (`Tests/Fixtures`, kept in
/// step by the hub test `route_tile_fixture`; synthetic open-ocean lines).
@Suite struct RouteTilePayloadTests {
    static let fixtureKey = RouteTileKey(z: 10, x: 426, y: 483)!

    static func fixture(_ name: String = "route-tile-v1.bin") throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(name)")
        return try Data(contentsOf: url)
    }

    /// A payload v1 for `key` with `segments`, as the hub lays it out.
    static func payload(_ key: RouteTileKey, _ segments: [RouteTileSegment]) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        u32(1)
        guard !segments.isEmpty else {
            u32(0)
            return data
        }
        for v in [1, UInt32(key.z), UInt32(key.x), UInt32(key.y), UInt32(segments.count * 8)] { u32(v) }
        return data + RouteTileSegment.bytes(segments)
    }

    @Test func theHubBuildersTileDecodesSegmentBySegment() throws {
        let data = try Self.fixture()
        let tile = try RouteTilePayload.decode(data, for: Self.fixtureKey)
        #expect(tile.key == Self.fixtureKey)
        // Three walk segments (the walk was drawn twice and is stored once) and three of the drive.
        let expected: [[Int16]] = [
            [341, 202, 341, 198], [341, 206, 341, 202], [341, 210, 341, 206],
            [341, 210, 361, 210], [361, 210, 381, 199], [381, 199, 401, 199]
        ]
        #expect((0..<tile.segmentCount).map { i in
            let s = tile.segment(i)
            return [s.x1, s.y1, s.x2, s.y2]
        } == expected)
        #expect(data.count == 24 + tile.segmentCount * 8)
        #expect(!tile.isSaturated)
        // The walk starts at the base point and goes north (up the tile); the drive goes east. Every
        // segment has an endpoint inside the tile, and they are sorted and unique like the hub's.
        var previous: [Int16]?
        for index in 0..<tile.segmentCount {
            let s = tile.segment(index)
            let inside = (0..<512).contains(s.x1) && (0..<512).contains(s.y1)
                || (0..<512).contains(s.x2) && (0..<512).contains(s.y2)
            #expect(inside)
            let current = [s.x1, s.y1, s.x2, s.y2]
            if let previous { #expect(previous.lexicographicallyPrecedes(current)) }
            previous = current
        }
        // Read back through the raw bytes: segment 0 is the first four i16 after the 24-byte header.
        let raw = [UInt8](data)
        let first = tile.segment(0)
        #expect(first.x1 == Int16(bitPattern: UInt16(raw[24]) | UInt16(raw[25]) << 8))
        #expect(first.y2 == Int16(bitPattern: UInt16(raw[30]) | UInt16(raw[31]) << 8))
    }

    @Test func anEmptyTileIsEightBytesWithoutSegments() throws {
        let tile = try RouteTilePayload.decode(Self.payload(Self.fixtureKey, []), for: Self.fixtureKey)
        #expect(tile.segmentCount == 0)
    }

    @Test func aPayloadForAnotherTileALaterFormatOrCutShortIsRefused() throws {
        let data = try Self.fixture()
        #expect(throws: RouteTilePayloadError.wrongTile) {
            try RouteTilePayload.decode(data, for: RouteTileKey(z: 10, x: 427, y: 483)!)
        }
        var later = data
        later[0] = 3
        #expect(throws: RouteTilePayloadError.unsupportedVersion(3)) {
            try RouteTilePayload.decode(later, for: Self.fixtureKey)
        }
        #expect(throws: RouteTilePayloadError.truncated) {
            try RouteTilePayload.decode(data.dropLast(3), for: Self.fixtureKey)
        }
        #expect(throws: RouteTilePayloadError.truncated) {
            try RouteTilePayload.decode(data + Data([0, 0, 0, 0, 0, 0, 0, 0]), for: Self.fixtureKey)
        }
        #expect(throws: RouteTilePayloadError.truncated) { try RouteTilePayload.decode(Data([1, 0, 0]), for: Self.fixtureKey) }
    }

    @Test func aTileAtTheHubsSegmentBudgetIsSaturated() throws {
        let key = RouteTileKey(z: 13, x: 100, y: 200)!
        let full = [RouteTileSegment](
            repeating: RouteTileSegment(x1: 1, y1: 2, x2: 3, y2: 4), count: RouteTilePayload.segmentBudget)
        #expect(try RouteTilePayload.decode(Self.payload(key, full), for: key).isSaturated)
        #expect(try !RouteTilePayload.decode(Self.payload(key, Array(full.dropLast())), for: key).isSaturated)
    }

    @Test func payloadV2FromTheHubsBuilderCarriesDaysSpeedBinsAndWeights() throws {
        // hub/tests/route_tile_fixture.rs: 2026-06-14 a walk at 1.4 m/s (bin 39); 2026-06-13 a drive at
        // 20 m/s (bin 101) and the walk again (kept on 2026-06-14, weight 2); 2026-06-12 a line of unknown
        // speed.
        let data = try Self.fixture("route-tile-v2.bin")
        let tile = try RouteTilePayload.decode(data, for: Self.fixtureKey)
        #expect(tile.hasDetail)
        #expect(tile.days == ["2026-06-14", "2026-06-13", "2026-06-12"].compactMap(LocalDay.init))
        let v1 = try RouteTilePayload.decode(try Self.fixture(), for: Self.fixtureKey)
        let walk: Set<[Int16]> = [[341, 202, 341, 198], [341, 206, 341, 202], [341, 210, 341, 206]]
        let drive: Set<[Int16]> = [[341, 210, 361, 210], [361, 210, 381, 199], [381, 199, 401, 199]]
        var west: [[Int16]] = []
        for index in 0..<tile.segmentCount {
            let s = tile.segment(index)
            let key = [s.x1, s.y1, s.x2, s.y2]
            if walk.contains(key) {
                #expect(tile.day(index) == LocalDay("2026-06-14") && tile.speedBin(index) == 39 && tile.weight(index) == 2)
            } else if drive.contains(key) {
                #expect(tile.day(index) == LocalDay("2026-06-13") && tile.speedBin(index) == 101 && tile.weight(index) == 1)
            } else {
                #expect(tile.day(index) == LocalDay("2026-06-12") && tile.speedBin(index) == nil && tile.weight(index) == 1)
                west.append(key)
            }
        }
        #expect(!west.isEmpty)
        // The v1 segments are all there, once each and in v1's order among the rest.
        let shared: [[Int16]] = [
            [341, 202, 341, 198], [341, 206, 341, 202], [341, 210, 341, 206],
            [341, 210, 361, 210], [361, 210, 381, 199], [381, 199, 401, 199]
        ]
        let projected = (0..<tile.segmentCount).map { index in
            let s = tile.segment(index)
            return [s.x1, s.y1, s.x2, s.y2]
        }.filter { shared.contains($0) }
        #expect(projected == shared)
        // Layout: 24-byte head, three 10-byte days, the u32 count, 12 bytes a segment.
        #expect(data.count == 24 + 30 + 4 + tile.segmentCount * 12)
        // A v1 tile has neither days nor speeds, and every segment weighs one visit.
        #expect(!v1.hasDetail && v1.day(0) == nil && v1.speedBin(0) == nil && v1.weight(0) == 1)
    }

    @Test func payloadV2IsRefusedWhenCutShortOrOutOfRange() throws {
        let data = try Self.fixture("route-tile-v2.bin")
        #expect(try RouteTilePayload.decode(Data([2, 0, 0, 0, 0, 0, 0, 0]), for: Self.fixtureKey).segmentCount == 0)
        #expect(throws: RouteTilePayloadError.truncated) { try RouteTilePayload.decode(data.dropLast(1), for: Self.fixtureKey) }
        #expect(throws: RouteTilePayloadError.wrongTile) {
            try RouteTilePayload.decode(data, for: RouteTileKey(z: 10, x: 427, y: 483)!)
        }
        let first = 24 + 30 + 4
        var badDay = data
        badDay[first + 8] = 3
        #expect(throws: RouteTilePayloadError.truncated) { try RouteTilePayload.decode(badDay, for: Self.fixtureKey) }
        var badBin = data
        badBin[first + 10] = UInt8(RouteTilePayload.maxSpeedBin + 1)
        #expect(throws: RouteTilePayloadError.truncated) { try RouteTilePayload.decode(badBin, for: Self.fixtureKey) }
        var noWeight = data
        noWeight[first + 11] = 0
        #expect(throws: RouteTilePayloadError.truncated) { try RouteTilePayload.decode(noWeight, for: Self.fixtureKey) }
        var badDate = data
        badDate[24 + 5] = UInt8(ascii: "1")
        badDate[24 + 6] = UInt8(ascii: "3")
        #expect(throws: RouteTilePayloadError.truncated) { try RouteTilePayload.decode(badDate, for: Self.fixtureKey) }
    }

    @Test func payloadV2ReadsTheDocumentedMaximumOf65535Days() throws {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        for v: UInt32 in [2, 1, UInt32(Self.fixtureKey.z), UInt32(Self.fixtureKey.x), UInt32(Self.fixtureKey.y), 65_535] { u32(v) }
        // Every entry its own date, so a day index cut short (to 8 bits, say) reads another day, not the same one.
        let first = LocalDay("1900-01-01")!.civilDayNumber
        let dates = (0..<65_535).map { LocalDay(civilDayNumber: first + $0)! }
        for date in dates { data.append(contentsOf: Array(date.description.utf8)) }
        u32(1)
        for v: Int16 in [0, 0, 10, 10] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: UInt16(65_534).littleEndian) { data.append(contentsOf: $0) }
        // Speed bin 1, weight 1.
        data.append(contentsOf: [1, 1])
        let tile = try RouteTilePayload.decode(data, for: Self.fixtureKey)
        #expect(tile.days.count == 65_535)
        #expect(tile.days == dates)
        #expect(tile.day(0) == dates[65_534])
        #expect(tile.day(0) != dates[0] && tile.day(0) != dates[255] && tile.day(0) != dates[65_534 & 0xFF])
        #expect(data.count <= RouteTilePayload.maxPayloadBytes)
    }

    /// Counts the payload announces past what it carries are refused, not trapped on or multiplied into a
    /// wrapped length (a 32-bit consumer reads them as `UInt32` and checks the bytes first).
    @Test func announcedCountsPastThePayloadAreRefused() {
        func payload(_ version: UInt32, _ fields: [UInt32]) -> Data {
            var data = Data()
            let key = Self.fixtureKey
            for v in [version, 1, UInt32(key.z), UInt32(key.x), UInt32(key.y)] + fields {
                withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }
        // v1: a blob length of 4 GiB less one, v2: a day count then a segment count of the same size.
        #expect(throws: RouteTilePayloadError.truncated) {
            try RouteTilePayload.decode(payload(1, [0xFFFF_FFFF]), for: Self.fixtureKey)
        }
        #expect(throws: RouteTilePayloadError.truncated) {
            try RouteTilePayload.decode(payload(2, [0xFFFF_FFFF]), for: Self.fixtureKey)
        }
        #expect(throws: RouteTilePayloadError.truncated) {
            try RouteTilePayload.decode(payload(2, [0, 0xFFFF_FFFF]), for: Self.fixtureKey)
        }
        #expect(throws: RouteTilePayloadError.truncated) {
            try RouteTilePayload.decode(payload(2, [0, 0x2AAA_AAAB]), for: Self.fixtureKey)
        }
    }

    /// The speed-to-bin contract, mirrored in hub/src/geo/tiles.rs (`SPEED_BIN_CONTRACT`): change both together.
    static let speedBinContract: [(Double, Int)] = [
        (0.0, 0), (0.25, 0), (0.2611, 1), (0.5, 16), (1.0, 32), (1.4, 39), (1.9444, 47), (4.1667, 64),
        (9.7222, 84), (13.9, 92), (25.0, 106), (36.0, 114), (250.0, 159), (1.0e6, 239)
    ]

    @Test func speedBinsFollowTheHubsContract() {
        for (speed, bin) in Self.speedBinContract {
            #expect(RouteTilePayload.speedBin(metresPerSecond: speed) == bin, "\(speed) m/s")
        }
        #expect(RouteTilePayload.speedBin(metresPerSecond: nil) == nil)
        #expect(RouteTilePayload.speedBin(metresPerSecond: -1) == nil)
        #expect(RouteTilePayload.speedBin(metresPerSecond: .infinity) == RouteTilePayload.maxSpeedBin)
        #expect(RouteTilePayload.speed(ofBin: -1) == nil)
        #expect(RouteTilePayload.speed(ofBin: RouteTilePayload.maxSpeedBin + 1) == nil)
        for bin in 1..<RouteTilePayload.maxSpeedBin {
            let speed = RouteTilePayload.speed(ofBin: bin) ?? 0
            #expect(RouteTilePayload.speedBin(metresPerSecond: speed) == bin, "bin \(bin)")
        }
    }

    @Test func keysStayInTheHubsRangeAndFindTheirAncestors() {
        #expect(RouteTileKey(z: 1, x: 0, y: 0) == nil)
        #expect(RouteTileKey(z: 17, x: 0, y: 0) == nil)
        #expect(RouteTileKey(z: 2, x: 4, y: 0) == nil)
        #expect(RouteTileKey(z: 16, x: 65_535, y: 65_535) != nil)
        let key = RouteTileKey(z: 13, x: 4_097, y: 2_051)!
        #expect(key.children.count == 4)
        #expect(key.children.allSatisfy { $0.ancestor(levels: 1) == key })
        #expect(RouteTileKey(z: 16, x: 0, y: 0)!.children.isEmpty)
        #expect(key.ancestor(levels: 1) == RouteTileKey(z: 12, x: 2_048, y: 1_025))
        #expect(key.ancestor(levels: 11) == RouteTileKey(z: 2, x: 2, y: 1))
        #expect(key.ancestor(levels: 12) == nil)
    }
}
