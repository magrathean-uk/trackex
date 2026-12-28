import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

private func data(_ path: String) throws -> Data { try Data(contentsOf: fixture(path)) }

/// Every reply decoder of the client against the contract fixtures: valid files decode, invalid ones are refused.
@Suite("HubClient reply decoding against the contract fixtures")
struct HubClientWireTests {
    @Test(arguments: ["hub/valid/days--empty-range.json", "hub/valid/days--first-page-with-cursor.json",
                      "history/valid/days--zone-day.json"])
    func validDaysDecode(_ path: String) throws {
        _ = try HubWire.daysPage(try data(path))
    }

    @Test func zoneDayDetailMatchesTheCorePointCodec() throws {
        let body = try data("history/valid/day-detail--zone-day.json")
        let page = try HubWire.dayDetailPage(body)
        let raw = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let reference = try JSONDecoder().decode(
            [Point].self, from: JSONSerialization.data(withJSONObject: raw["points"] ?? []))
        #expect(page.points == reference)
        #expect(page.date == LocalDay(year: 2026, month: 6, day: 14))
        #expect(page.cursor == nil)
        #expect(page.points.contains { $0.synthetic && $0.breakBefore })
    }

    @Test(arguments: ["hub/valid/tracks--all-empty.json", "history/valid/tracks--zone-day-level0.json",
                      "history/valid/tracks--zone-day-level3.json"])
    func validTracksDecode(_ path: String) throws {
        let page = try HubWire.tracksPage(try data(path))
        for track in page.days {
            #expect(track.lines.allSatisfy { $0.coordinates.count >= 2 && $0.visits >= 1 })
        }
    }

    @Test func zoneDayLevel0KeepsEverySegmentApart() throws {
        let page = try HubWire.tracksPage(try data("history/valid/tracks--zone-day-level0.json"))
        #expect(page.days.first?.lines.map(\.coordinates.count) == [4, 4, 7, 3, 2])
        #expect(page.days.first?.lines.first?.coordinates.first == Coordinate(latitude: 50, longitude: 10))
    }

    @Test func pairAndRotateRepliesDecode() throws {
        let paired = try HubWire.pairReply(try data("hub/valid/pair-response--paired.json"))
        #expect(!paired.atMaxLifetime)
        let rotated = try HubWire.pairReply(try data("hub/valid/pair-response--rotate-max-lifetime.json"))
        #expect(rotated.atMaxLifetime)
    }

    @Test func otherValidRepliesDecode() throws {
        try HubWire.ingestOK(try data("hub/valid/ingest-ok--reply.json"))
        #expect(try HubWire.deleted(try data("history/valid/deleted--detour-circle.json")) == 2)
        for name in ["error--invalid-radius.json", "error--too-many-features.json", "error--unauthorized.json"] {
            _ = try HubWire.errorEnvelope(try data("hub/valid/\(name)"))
        }
        #expect(try HubWire.errorEnvelope(try data("hub/valid/error--unauthorized.json")).code == "unauthorized")
    }

    /// The schema limits count code points, so 600 letters with combining accents (600 characters, 1200
    /// code points) are over the 512 and 1024 limits.
    @Test func lengthLimitsCountCodePointsNotCharacters() throws {
        let accented = String(repeating: "e\u{301}", count: 600)
        #expect(accented.count == 600)
        let longMessage = #"{"error":{"code":"bad_request","message":"\#(accented)"}}"#
        #expect(throws: HubWireError.self) { _ = try HubWire.errorEnvelope(Data(longMessage.utf8)) }
        let longCursor = #"{"days":[],"cursor":"\#(accented)"}"#
        #expect(throws: HubWireError.self) { _ = try HubWire.daysPage(Data(longCursor.utf8)) }
        let fine = String(repeating: "e\u{301}", count: 200)
        let okMessage = #"{"error":{"code":"bad_request","message":"\#(fine)"}}"#
        #expect(try HubWire.errorEnvelope(Data(okMessage.utf8)).message == fine)
    }

    @Test func printedInvitationParses() throws {
        let invitation = try HubInvitation(invitationJSON: try data("hub/valid/invitation--printed.json"))
        #expect(invitation.hubURL.scheme == "https")
        #expect(HubWire.isPin(invitation.tlsPin))
    }

    /// B6 review: a repeated member (even spelt with an escape) is refused; distinct names in nested objects are not.
    @Test func anInvitationRepeatingAMemberIsRefused() throws {
        let printed = try #require(String(bytes: try data("hub/valid/invitation--printed.json"), encoding: .utf8))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let repeated = printed.replacingOccurrences(of: "{", with: #"{"hub_url":"https://other.example:8443","#)
        let escaped = printed.replacingOccurrences(of: "{", with: #"{"hub\u005furl":"https://other.example:8443","#)
        #expect(throws: HubWireError.self) { try HubInvitation(invitationJSON: Data(repeated.utf8)) }
        #expect(throws: HubWireError.self) { try HubInvitation(invitationJSON: Data(escaped.utf8)) }
        #expect(JSONMembers.hasDuplicate(Data(#"{"a":{"b":1},"c":[{"b":2},{"b":3}],"d":"a"}"#.utf8)) == false)
        #expect(JSONMembers.hasDuplicate(Data(#"{"a":{"b":1,"b":2}}"#.utf8)))
    }

    @Test(arguments: ["invitation--uppercase-pin.json", "invitation--plain-http.json", "invitation--offset-expires-at.json"])
    func invalidInvitationsAreRefused(_ name: String) throws {
        #expect(throws: HubWireError.self) { try HubInvitation(invitationJSON: try data("hub/invalid/\(name)")) }
    }

    @Test(arguments: [
        "pair-response--short-token.json", "pair-response--offset-expires-at.json", "tracks--one-point-line.json",
        "tracks--level-4.json", "day-detail--empty-cursor.json", "days--date-not-calendar.json",
        "days--missing-cursor.json", "deleted--negative.json", "ingest-ok--not-ok.json", "ingest-ok--extra-member.json",
        "error--flat-envelope.json", "error--code-with-capitals.json"
    ])
    func invalidRepliesAreRefused(_ name: String) throws {
        let body = try data("hub/invalid/\(name)")
        let decoders: [String: (Data) throws -> Void] = [
            "pair-response": { _ = try HubWire.pairReply($0) }, "tracks": { _ = try HubWire.tracksPage($0) },
            "day-detail": { _ = try HubWire.dayDetailPage($0) }, "days": { _ = try HubWire.daysPage($0) },
            "deleted": { _ = try HubWire.deleted($0) }, "ingest-ok": { try HubWire.ingestOK($0) },
            "error": { _ = try HubWire.errorEnvelope($0) }
        ]
        let schema = name.components(separatedBy: "--")[0]
        let decoder = try #require(decoders[schema], "no decoder for \(schema)")
        #expect(throws: HubWireError.self) { try decoder(body) }
    }

    @Test func pointRefusesUnknownMembersAndOffsetTimestamps() throws {
        let base = try #require(JSONSerialization.jsonObject(
            with: data("history/valid/day-detail--zone-day.json")) as? [String: Any])
        let first = try #require((base["points"] as? [[String: Any]])?.first)
        var extra = first
        extra["device_id"] = "x"
        var offset = first
        offset["timestamp"] = "2026-06-14T08:00:00+01:00"
        var flag = first
        flag["keep"] = 1
        for bad in [extra, offset, flag] {
            #expect(throws: HubWireError.self) { try HubWire.point(bad, "point") }
        }
        #expect(try HubWire.point(first, "point").timestamp == Date(timeIntervalSince1970: 1_781_420_400))
    }

    /// #74: a time and an offset that are each valid can still make a local date outside years 1 to 9999.
    @Test func pointRefusesALocalDateOutsideTheCalendar() throws {
        let base = try #require(JSONSerialization.jsonObject(
            with: data("history/valid/day-detail--zone-day.json")) as? [String: Any])
        var point = try #require((base["points"] as? [[String: Any]])?.first)
        for (time, offset, valid) in [
            ("0001-01-01T00:59:59.999Z", -60, false), ("0001-01-01T01:00:00Z", -60, true),
            ("9999-12-31T22:59:59.999Z", 60, true), ("9999-12-31T23:00:00Z", 60, false)
        ] {
            point["timestamp"] = time
            point["utc_offset_min"] = offset
            if valid {
                #expect(try HubWire.point(point, "point").calendarDay != nil)
            } else {
                #expect(throws: HubWireError.self) { try HubWire.point(point, "point") }
            }
        }
    }

    @Test func utcTimestampsKeepMilliseconds() {
        #expect(HubWire.utcDate("2026-06-14T07:00:00.250Z") == Date(timeIntervalSince1970: 1_781_420_400.25))
        #expect(HubWire.utcDate("2026-02-30T07:00:00Z") == nil)
        #expect(HubWire.utcDate("2026-06-14T07:00:00.2500Z") == nil)
        #expect(HubWire.utcDate("2026-06-14T24:00:00Z") == nil)
    }
}
