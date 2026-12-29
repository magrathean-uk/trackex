import Foundation
import Testing
@testable import TrackexCore

private let fixtureRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("fixtures/overland")

private func files(_ kind: String) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: fixtureRoot.appendingPathComponent(kind), includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
}

private func fixture(_ path: String) throws -> Data {
    try Data(contentsOf: fixtureRoot.appendingPathComponent(path))
}

private func text(_ data: Data) -> String { String(bytes: data, encoding: .utf8) ?? "" }

private func body(_ props: String, coordinates: String = "[10.0,50.0]") -> Data {
    Data(#"{"locations":[{"type":"Feature","geometry":{"type":"Point","coordinates":\#(coordinates)},"properties":{\#(props)}}]}"#.utf8)
}

@Suite struct OverlandCodecTests {
    @Test func fixturesExist() throws {
        #expect(try files("valid").count >= 6)
        #expect(try files("invalid").count >= 18)
    }

    @Test func everyValidFixtureRoundTripsOnSemanticFields() throws {
        for url in try files("valid") {
            let records = try OverlandCodec.decode(Data(contentsOf: url))
            let again = try OverlandCodec.decode(OverlandCodec.encode(records))
            #expect(records == again, "\(url.lastPathComponent)")
            #expect(!records.isEmpty)
        }
    }

    @Test func zoneBoundaryFlagsSurviveDecodingAndEncoding() throws {
        let data = try fixture("valid/overland-batch--zone-edge-and-break.json")
        let records = try OverlandCodec.decode(data)
        let expectedSynthetic = [false, false, true, true, false, false]
        let expectedBreaks = [false, false, false, true, false, false]
        let decodedSynthetic = records.map(\.point.synthetic)
        let decodedBreaks = records.map(\.point.breakBefore)
        #expect(decodedSynthetic == expectedSynthetic)
        #expect(decodedBreaks == expectedBreaks)

        let object = try JSONSerialization.jsonObject(with: OverlandCodec.encode(records))
        let payload = try #require(object as? [String: Any])
        let locations = try #require(payload["locations"] as? [[String: Any]])
        let properties = locations.compactMap { $0["properties"] as? [String: Any] }
        let encodedSynthetic = properties.map { $0["trackex_synthetic"] as? Bool ?? false }
        let encodedBreaks = properties.map { $0["trackex_break"] as? Bool ?? false }
        #expect(encodedSynthetic == expectedSynthetic)
        #expect(encodedBreaks == expectedBreaks)
    }

    @Test func everyInvalidFixtureIsRejected() throws {
        for url in try files("invalid") {
            #expect(throws: OverlandCodecError.self, "\(url.lastPathComponent)") {
                try OverlandCodec.decode(Data(contentsOf: url))
            }
        }
    }

    @Test func maxBatchHasExactly1000AndTooManyIsDistinct() throws {
        let max = try OverlandCodec.decode(fixture("valid/overland-batch--max-1000-features.json"))
        #expect(max.count == 1000)
        #expect(throws: OverlandCodecError.tooManyFeatures(1001)) {
            try OverlandCodec.decode(fixture("invalid/overland-batch--1001-features.json"))
        }
        #expect(throws: OverlandCodecError.tooManyFeatures(1001)) {
            try OverlandCodec.encode(Array(repeating: max[0], count: 1001))
        }
    }

    @Test func keepPointsAndEventsDecode() throws {
        let r = try OverlandCodec.decode(fixture("valid/overland-batch--keep-points-and-events.json"))
        #expect(r.count == 6)
        #expect(r[0].point.keep == false && r[1].point.keep == true)
        #expect(r[4].point.event == .arrived && r[5].point.event == .left)
        #expect(r[0].deviceID == "fixture-phone" && r[0].point.source == .phone)
        #expect(r[0].point.utcOffsetMinutes == 60)
        #expect(r[0].point.timestamp == Date(timeIntervalSince1970: 1_781_514_000))
        #expect(r[0].point.longitude == 10.0391 && r[0].point.latitude == 49.9998)
    }

    @Test func defaultsForMissingProperties() throws {
        let r = try OverlandCodec.decode(body(#""timestamp":"2026-06-15T09:00:00Z""#))
        let p = r[0].point
        #expect(r[0].deviceID == "" && p.source == .overland && p.event == nil)
        #expect(p.altitude == nil && p.speed == -1 && p.horizontalAccuracy == -1 && p.course == -1)
        #expect(!p.synthetic && !p.breakBefore && !p.keep && p.utcOffsetMinutes == 0)
    }

    @Test func negativeNumbersStoreAsMinusOneAndAltitudeKeepsSign() throws {
        let r = try OverlandCodec.decode(body(
            #""timestamp":"2026-06-15T09:00:00Z","speed":-3.5,"horizontal_accuracy":-20,"course":-0.5,"altitude":-12.5"#))
        #expect(r[0].point.speed == -1 && r[0].point.horizontalAccuracy == -1 && r[0].point.course == -1)
        #expect(r[0].point.altitude == -12.5)
    }

    @Test func timestampOffsetsAndMilliseconds() throws {
        func parse(_ t: String) throws -> Point { try OverlandCodec.decode(body("\"timestamp\":\"\(t)\""))[0].point }
        let a = try parse("2026-06-15T10:00:00.1239+01:00")
        #expect(a.utcOffsetMinutes == 60 && a.timestamp.epochMilliseconds == 1_781_514_000_123)
        let b = try parse("2026-06-15T10:00:00+0100")
        #expect(b.utcOffsetMinutes == 60 && b.timestamp.epochMilliseconds == 1_781_514_000_000)
        let c = try parse("2026-06-15T10:00:00-05:30")
        #expect(c.utcOffsetMinutes == -330)
        for bad in ["2026-06-15 10:00:00Z", "2026-06-15T24:00:00Z", "2026-06-15T10:00:60Z", "2026-06-15T10:00:00+15:00",
                    "2026-06-15T10:00:00.Z", "2026-06-15T10:00Z", "2026-06-15T10:00:00Zx", "2026-13-01T10:00:00Z"] {
            #expect(throws: OverlandCodecError.self, "\(bad)") { try parse(bad) }
        }
    }

    @Test func rejectionsBeyondTheFixtures() throws {
        let ts = #""timestamp":"2026-06-15T09:00:00Z""#
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(Data("[]".utf8)) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(Data()) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts + #","course":360"#)) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts + #","altitude":null"#)) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts + #","device_id":5"#)) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts + #","trackex_keep":1"#)) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: "[10.0,\"50\"]")) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: "[10.0,50.0,")) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: "[NaN,50.0]")) }
        #expect(try OverlandCodec.decode(body(ts, coordinates: "[10.0,50.0,120.5]")).count == 1)
    }

    /// Each body is a valid one-feature batch with a single defect that only the parser can see.
    @Test func parserRejectsOneDefectInAnOtherwiseValidBatch() throws {
        let ts = #""timestamp":"2026-06-15T09:00:00Z""#
        let valid = text(body(ts))
        #expect(try OverlandCodec.decode(Data(valid.utf8)).count == 1)

        #expect(throws: OverlandCodecError.invalid("trailing content")) {
            try OverlandCodec.decode(Data((valid + " x").utf8))
        }

        let member = valid.dropFirst().dropLast()
        let repeated = "{\(member),\(member)}"
        #expect(throws: OverlandCodecError.invalid("duplicate member \"locations\" at byte \(repeated.utf8.count - 1)")) {
            try OverlandCodec.decode(Data(repeated.utf8))
        }

        // The model ignores unknown members, so it cannot reject this value on the parser's behalf.
        let notANumber = text(body(ts + #","wifi":NaN"#))
        let offset = notANumber.utf8.count - "NaN}}]}".utf8.count
        #expect(throws: OverlandCodecError.invalid("invalid value at byte \(offset)")) {
            try OverlandCodec.decode(Data(notANumber.utf8))
        }
    }

    @Test func unknownMembersAreIgnored() throws {
        let json = #"{"current":{"a":1},"locations":[{"type":"Feature","extra":[1],"geometry":{"type":"Point","coordinates":[1,2]},"#
            + #""properties":{"timestamp":"2026-06-15T09:00:00Z","wifi":"x"}}]}"#
        let data = Data(json.utf8)
        #expect(try OverlandCodec.decode(data).count == 1)
    }

    @Test func encodeEmptyFails() {
        #expect(throws: OverlandCodecError.invalid("locations is empty")) { try OverlandCodec.encode([OverlandRecord]()) }
    }

    @Test func encodedShapeUsesLocalOffsetAndOnlyTrueFlags() throws {
        let p = Point(timestamp: Date(epochMilliseconds: 1_781_514_000_250), utcOffsetMinutes: 60, latitude: 50, longitude: 10,
                      altitude: nil, horizontalAccuracy: 5, speed: 1, course: 90, source: .watch, event: .left, keep: true)
        let text = text(try OverlandCodec.encode([p], deviceID: "d"))
        #expect(text.contains("\"timestamp\":\"2026-06-15T10:00:00.250+01:00\""))
        #expect(text.contains("\"trackex_keep\":true") && !text.contains("trackex_break") && !text.contains("altitude"))
        #expect(text.contains("\"coordinates\":[10,50]"))
    }

    @Test func pointJSONRoundTripsAndRejectsMissingMembers() throws {
        let p = Point(timestamp: Date(epochMilliseconds: 1_781_514_000_250), utcOffsetMinutes: -330, latitude: 50.5, longitude: -10.25,
                      altitude: 12, horizontalAccuracy: 5, speed: -1, course: 0, source: .gpx, event: .arrived,
                      synthetic: true, breakBefore: true, keep: true)
        let data = try JSONEncoder().encode(p)
        #expect(try JSONDecoder().decode(Point.self, from: data) == p)
        #expect(text(data).contains("\"timestamp\":\"2026-06-15T09:00:00.250Z\""))
        let q = Point(timestamp: Date(epochMilliseconds: 0), utcOffsetMinutes: 0, latitude: 0, longitude: 0, altitude: nil,
                      horizontalAccuracy: 1, speed: 1, course: 1, source: .phone)
        #expect(try JSONDecoder().decode(Point.self, from: JSONEncoder().encode(q)) == q)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Point.self, from: Data(#"{"lat":1}"#.utf8)) }
    }

    @Test func schemaMemberRulesOnDecode() throws {
        let ts = #""timestamp":"2026-06-15T09:00:00Z""#
        #expect(try OverlandCodec.decode(body(ts + #","trackex_event":null"#))[0].point.event == nil)
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts + #","trackex_source":null"#)) }
        #expect(try OverlandCodec.decode(body(ts + #","trackex_source":"watch""#))[0].point.source == .watch)
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: "[10.0,50.0,1.0,2.0]")) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: "[10.0,50.0,\"x\"]")) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: "[10.0,50.0,null]")) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: #"[10.0,50.0],"bbox":[1,2,3,4]"#)) }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts, coordinates: #"[10.0,50.0],"crs":null"#)) }
        let ok = String(repeating: "a", count: 128), long = String(repeating: "a", count: 129)
        #expect(try OverlandCodec.decode(body(ts + #","device_id":"\#(ok)""#))[0].deviceID == ok)
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(ts + #","device_id":"\#(long)""#)) }
    }

    @Test func encodeRejectsNonFiniteNumbersAndLongDeviceID() throws {
        func point(speed: Double = 1, accuracy: Double = 5, altitude: Double? = nil, course: Double = 0) -> Point {
            Point(timestamp: Date(epochMilliseconds: 0), utcOffsetMinutes: 0, latitude: 1, longitude: 1, altitude: altitude,
                  horizontalAccuracy: accuracy, speed: speed, course: course, source: .phone)
        }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.encode([point(speed: .nan)], deviceID: "d") }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.encode([point(accuracy: .infinity)], deviceID: "d") }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.encode([point(altitude: .infinity)], deviceID: "d") }
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.encode([point(course: .nan)], deviceID: "d") }
        #expect(throws: OverlandCodecError.self) {
            try OverlandCodec.encode([point()], deviceID: String(repeating: "a", count: 129))
        }
        _ = try OverlandCodec.encode([point()], deviceID: String(repeating: "a", count: 128))
    }

    /// Unknown member names that differ only canonically (one precomposed, one with a combining accent) are two
    /// names; the same name spelt with an escape is still a repeat.
    @Test func canonicallyEquivalentUnknownMemberNamesAreNotDuplicates() throws {
        let ts = #""timestamp":"2026-03-01T12:00:00Z""#
        let distinct = ts + #","caf\u00e9":1,"cafe\u0301":2"#
        #expect(try OverlandCodec.decode(body(distinct)).count == 1)
        let repeated = ts + #","cafe\u0301":1,"cafe\u0301":2"#
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(repeated)) }
        let spelledTwice = ts + #","caf\u0065":1,"cafe":2"#
        #expect(throws: OverlandCodecError.self) { try OverlandCodec.decode(body(spelledTwice)) }
    }
}
