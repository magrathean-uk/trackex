import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

private enum Kind: String, CaseIterable {
    case point = "point--"
    case batch = "watch-batch--"
    case phoneContext = "watch-phone-context--"
    case watchContext = "watch-context--"

    init(_ url: URL) throws {
        let name = url.lastPathComponent
        // Longest prefix first: "watch-phone-context--" also starts with "watch-".
        let match = Kind.allCases.sorted { $0.rawValue.count > $1.rawValue.count }.first { name.hasPrefix($0.rawValue) }
        self = try #require(match, "unknown fixture kind \(name)")
    }

    /// Decodes and re-encodes; returns the encoded body.
    func roundTrip(_ data: Data) throws -> Data {
        switch self {
        case .point:
            let value = try WatchPayloadCodec.decodePoint(data)
            let again = try WatchPayloadCodec.encode(value)
            #expect(try WatchPayloadCodec.decodePoint(again) == value)
            return again
        case .batch:
            let value = try WatchPayloadCodec.decodeBatch(data)
            let again = try WatchPayloadCodec.encode(value)
            #expect(try WatchPayloadCodec.decodeBatch(again) == value)
            return again
        case .phoneContext:
            let value = try WatchPayloadCodec.decodePhoneContext(data)
            let again = try WatchPayloadCodec.encode(value)
            #expect(try WatchPayloadCodec.decodePhoneContext(again) == value)
            return again
        case .watchContext:
            let value = try WatchPayloadCodec.decodeWatchContext(data)
            let again = try WatchPayloadCodec.encode(value)
            #expect(try WatchPayloadCodec.decodeWatchContext(again) == value)
            return again
        }
    }
}

@Suite struct WatchPayloadCodecTests {
    @Test func stampedWatchReportsCarryAnOptionalCountWithoutChangingTheBody() throws {
        let body = try WatchPayloadCodec.encode(WatchContext(installID: UUID(), state: .full, lastSeq: 6, ackedSeq: 4))
        var report = WatchPayloadCodec.envelope(body)
        report[WatchErase.sentAtKey] = Date()
        #expect(try WatchPayloadCodec.watchReport(report).waitingPoints == nil)
        report[WatchContext.waitingPointsKey] = 17
        #expect(try WatchPayloadCodec.body(ofWatchTraffic: report) == body)
        let context = try WatchPayloadCodec.watchReport(report)
        #expect(context.waitingPoints == 17)
        #expect(context.ackedSeq == 4)
        #expect(try WatchPayloadCodec.encode(context) == body)
    }

    @Test func fixturesExist() throws {
        #expect(try watchFixtures("valid").count == 19)
        #expect(try watchFixtures("invalid").count == 22)
    }

    @Test func everyValidFixtureDecodesAndEncodesToTheSameJSON() throws {
        for url in try watchFixtures("valid") {
            let data = try Data(contentsOf: url)
            let encoded = try Kind(url).roundTrip(data)
            // The watch ignores the context's mode (mechanism A only) and always writes "a".
            if url.lastPathComponent == "watch-phone-context--mode-b-no-zones.json" {
                #expect((String(bytes: encoded, encoding: .utf8) ?? "").contains("\"mode\":\"a\""))
            } else {
                #expect(try sameJSON(encoded, data), "\(url.lastPathComponent)")
            }
        }
    }

    @Test func everyInvalidFixtureIsRejected() throws {
        for url in try watchFixtures("invalid") {
            let data = try Data(contentsOf: url)
            #expect(throws: WatchPayloadError.self, "\(url.lastPathComponent)") { _ = try Kind(url).roundTrip(data) }
        }
    }

    @Test func decodedValuesMatchTheContract() throws {
        let context = try WatchPayloadCodec.decodePhoneContext(watchFixture("watch-phone-context--after-seq1"))
        #expect(context.staleAfterSeconds == 180)
        #expect(context.configVersion == 7)
        #expect(context.zones.map(\.radiusMetres) == [150, 400])
        #expect(context.ack == WatchAck(installID: try #require(UUID(uuidString: "3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43")), ackedSeq: 2))
        #expect(context.heartbeatAt == Date(timeIntervalSince1970: 1_781_605_200))
        #expect(try WatchPayloadCodec.decodePhoneContext(watchFixture("watch-phone-context--first-launch-no-ack")).ack == nil)

        let batch = try WatchPayloadCodec.decodeBatch(watchFixture("watch-batch--out-of-order-1-of-2-seq2"))
        #expect(batch.seq == 2)
        #expect(batch.points.allSatisfy { $0.source == .watch })
        let state = try WatchPayloadCodec.decodeWatchContext(watchFixture("watch-context--needs-re-arm"))
        #expect(state.state == .needsReArm)
        #expect(state.lastSeq == 4)
    }

    @Test func encoderRefusesWhatTheSchemaRejects() throws {
        let id = UUID()
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.encode(WatchBatch(installID: id, seq: 0, points: [watchPoint(0)])) }
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.encode(WatchBatch(installID: id, seq: 1, points: [])) }
        let tooMany = (0...Contract.maxWatchBatchPoints).map { watchPoint($0) }
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.encode(WatchBatch(installID: id, seq: 1, points: tooMany)) }
        let full = Array(tooMany.dropLast())
        let largest = try WatchPayloadCodec.encode(WatchBatch(installID: id, seq: 1, points: full))
        #expect(try WatchPayloadCodec.decodeBatch(largest).points.count == 500)
        var phone = watchPoint(0)
        phone.source = .phone
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.encode(WatchBatch(installID: id, seq: 1, points: [phone])) }
        let context = PhoneContext(heartbeatAt: Date(), zones: [], staleAfterSeconds: 29, configVersion: 0, ack: nil)
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.encode(context) }
    }

    @Test func utcTimestampsKeepMillisecondsAndRejectOffsets() throws {
        let date = Date(timeIntervalSince1970: 1_781_605_200.123)
        #expect(UTCTimestamp.format(date) == "2026-06-16T10:20:00.123Z")
        #expect(UTCTimestamp.parse("2026-06-16T10:20:00.123Z") == date)
        #expect(UTCTimestamp.parse("2026-06-16T10:20:00.5Z") == Date(timeIntervalSince1970: 1_781_605_200.5))
        #expect(UTCTimestamp.format(Date(timeIntervalSince1970: 1_781_605_200)) == "2026-06-16T10:20:00Z")
        for bad in ["2026-06-16T11:20:00+01:00", "2026-06-16T10:20:00.1234Z", "2026-02-30T10:20:00Z", "2026-06-16 10:20:00Z"] {
            #expect(UTCTimestamp.parse(bad) == nil, "\(bad)")
        }
    }

    /// DEC-056: schema 1 has no floor, schema 2 carries `acked_seq`; both round-trip as sent.
    @Test func watchContextSchemaOneAndTwo() throws {
        let legacy = try WatchPayloadCodec.decodeWatchContext(watchFixture("watch-context--schema1-legacy"))
        #expect(legacy.ackedSeq == nil)
        #expect(legacy.lastSeq == 6)
        let floor = try WatchPayloadCodec.decodeWatchContext(watchFixture("watch-context--schema2-floor"))
        #expect(floor.ackedSeq == 3)
        #expect(floor.lastSeq == 6)
        let id = UUID()
        let two = try WatchPayloadCodec.encode(WatchContext(installID: id, state: .full, lastSeq: 6, ackedSeq: 6))
        #expect((String(bytes: two, encoding: .utf8) ?? "").contains("\"schema\":2"))
        #expect(try WatchPayloadCodec.decodeWatchContext(two).ackedSeq == 6)
        let one = try WatchPayloadCodec.encode(WatchContext(installID: id, state: .idle, lastSeq: 0))
        #expect((String(bytes: one, encoding: .utf8) ?? "").contains("\"schema\":1"))
        #expect(!(String(bytes: one, encoding: .utf8) ?? "").contains("acked_seq"))
    }

    @Test func aFloorAboveLastSeqOrAnUnknownSchemaIsRefused() throws {
        let id = UUID()
        #expect(throws: WatchPayloadError.self) {
            try WatchPayloadCodec.encode(WatchContext(installID: id, state: .full, lastSeq: 3, ackedSeq: 4))
        }
        func body(_ schema: String, ackedSeq: Int) -> Data {
            let id = "3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43"
            return Data(#"{"schema":\#(schema),"install_id":"\#(id)","watch_state":"full","last_seq":3,"acked_seq":\#(ackedSeq)}"#.utf8)
        }
        #expect(try WatchPayloadCodec.decodeWatchContext(body("2", ackedSeq: 3)).ackedSeq == 3)
        for (schema, acked) in [("2", 4), ("1", 2), ("\"2\"", 2)] {
            #expect(throws: WatchPayloadError.self, "\(schema) \(acked)") {
                try WatchPayloadCodec.decodeWatchContext(body(schema, ackedSeq: acked))
            }
        }
        // Sequences are bounded, so applying a floor never overflows.
        func seqs(_ last: Int, _ acked: Int) -> Data {
            Data(#"{"schema":2,"install_id":"\#(id)","watch_state":"full","last_seq":\#(last),"acked_seq":\#(acked)}"#.utf8)
        }
        let max = Contract.maxWatchSeq
        #expect(try WatchPayloadCodec.decodeWatchContext(seqs(max, max)).ackedSeq == max)
        for (last, acked) in [(Int.max, Int.max), (max + 1, 0), (Int.max, max)] {
            #expect(throws: WatchPayloadError.self, "\(last) \(acked)") {
                try WatchPayloadCodec.decodeWatchContext(seqs(last, acked))
            }
        }
        // The phone context stays schema 1.
        let phone = try WatchPayloadCodec.encode(
            PhoneContext(heartbeatAt: Date(), zones: [], staleAfterSeconds: 300, configVersion: 1, ack: nil))
        #expect((String(bytes: phone, encoding: .utf8) ?? "").contains("\"schema\":1"))
    }

    /// `JSONDecoder` keeps one value of a repeated member, so a known member named twice would pass the
    /// member check unless the body is scanned first.
    @Test func aKnownMemberNamedTwiceIsRefused() throws {
        let id = "3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43"
        let once = #"{"schema":2,"install_id":"\#(id)","watch_state":"full","last_seq":3,"acked_seq":3}"#
        #expect(try WatchPayloadCodec.decodeWatchContext(Data(once.utf8)).lastSeq == 3)
        let twice = #"{"schema":2,"install_id":"\#(id)","watch_state":"full","last_seq":3,"last_seq":2,"acked_seq":2}"#
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.decodeWatchContext(Data(twice.utf8)) }

        let head = #"{"schema":1,"heartbeat_at":"2026-06-16T10:20:00Z","zones":[{"lat":1,"lon":2,"radius_m":150"#
        let tail = #"}],"mode":"a","stale_after_s":180,"config_version":1,"ack":null}"#
        #expect(try WatchPayloadCodec.decodePhoneContext(Data((head + tail).utf8)).zones.map(\.centre.latitude) == [1])
        let repeated = head + #","lat":1"#
        #expect(throws: WatchPayloadError("duplicate member \"lat\" at byte \(repeated.utf8.count)")) {
            try WatchPayloadCodec.decodePhoneContext(Data((repeated + tail).utf8))
        }
    }

    /// The refusal names every unknown and missing member, sorted, for both context schemas.
    @Test func aRefusalNamesTheUnknownAndMissingMembers() {
        let id = "3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43"
        let refusals = [
            (#"{"schema":1,"install_id":"\#(id)","watch_state":"full","last_seq":3,"acked_seq":3}"#,
             #"members: unknown ["acked_seq"], missing [] at []"#),
            (#"{"schema":2,"install_id":"\#(id)","watch_state":"full","last_seq":3}"#,
             #"members: unknown [], missing ["acked_seq"] at []"#),
            (#"{"schema":2,"zeta":1,"alpha":1,"watch_state":"full","acked_seq":3}"#,
             #"members: unknown ["alpha", "zeta"], missing ["install_id", "last_seq"] at []"#)
        ]
        for (body, message) in refusals {
            #expect(throws: WatchPayloadError(message)) { try WatchPayloadCodec.decodeWatchContext(Data(body.utf8)) }
        }
    }

    @Test func envelopeCarriesOneDataMember() throws {
        let body = try watchFixture("watch-context--full")
        let dictionary = WatchPayloadCodec.envelope(body)
        #expect(try WatchPayloadCodec.body(of: dictionary) == body)
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.body(of: ["payload": "text"]) }
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.body(of: ["payload": body, "extra": 1]) }
    }

    /// #74: each member is valid, but the local date falls after 9999-12-31, so the phone has no day for the point.
    /// The batch is refused before anything is stored or acknowledged, and the Watch cannot send one either.
    @Test func aPointWithoutACalendarDateIsRefusedBothWays() throws {
        var point = Point(
            timestamp: Date(epochMilliseconds: 253_402_297_199_999), utcOffsetMinutes: 60, latitude: 10, longitude: -30,
            altitude: nil, horizontalAccuracy: 5, speed: 5, course: 0, source: .watch)
        func batch() -> WatchBatch { WatchBatch(installID: UUID(), seq: 1, points: [point]) }
        let body = try WatchPayloadCodec.encode(batch())
        #expect(try WatchPayloadCodec.decodeBatch(body).points == [point])
        let text = try #require(String(bytes: body, encoding: .utf8))
        let late = text.replacingOccurrences(of: "9999-12-31T22:59:59.999Z", with: "9999-12-31T23:00:00Z")
        #expect(late != text)
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.decodeBatch(Data(late.utf8)) }
        point.timestamp = Date(epochMilliseconds: 253_402_297_200_000)
        #expect(throws: WatchPayloadError.self) { try WatchPayloadCodec.encode(batch()) }
        // So the Watch never keeps such a fix, not even the one a takeover starts at.
        for exitTakeover in [false, true] {
            var spacing = PointSpacing()
            #expect(FixAdmission.keep(point, exitTakeover: exitTakeover, spacing: &spacing) == nil)
        }
    }
}
