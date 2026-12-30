import Foundation
import Testing
@testable import TrackexCore

@Suite struct InvitationReviewTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    private func invitation(host: String = "hub.example", expiresIn seconds: TimeInterval = 600) -> HubInvitation {
        HubInvitation(
            hubURL: URL(string: "https://\(host):8443")!, tlsPin: String(repeating: "9f", count: 32),
            code: "synthetic", expiresAt: now.addingTimeInterval(seconds))
    }

    @Test func theSummaryShowsHostAndTheFirstHalfOfTheFingerprint() {
        let summary = InvitationSummary(invitation())
        #expect(summary.host == "hub.example:8443")
        #expect(summary.fingerprintPrefix == String(repeating: "9F ", count: 16) + "\u{2026}")
        #expect(InvitationSummary.fingerprintPrefix(of: "6b2f91c4aabbcc") == "6B 2F 91 C4 \u{2026}")
    }

    @Test func aLongHostIsKeptWholeForTheViewToWrap() {
        let host = String(repeating: "a-long-label.", count: 8) + "example"
        #expect(InvitationSummary(invitation(host: host)).host == host + ":8443")
    }

    @Test func validityCountsDownAndExpiryIsExplained() {
        #expect(InvitationReview(invitation(expiresIn: 600)).validity(now: now) == .valid(minutesLeft: 10))
        #expect(InvitationReview(invitation(expiresIn: 600)).validityText(now: now) == "Valid for 10 more minutes")
        #expect(InvitationReview(invitation(expiresIn: 90)).validityText(now: now) == "Valid for 1 more minute")
        #expect(InvitationReview(invitation(expiresIn: 30)).validityText(now: now) == "Valid for less than a minute")
        #expect(InvitationReview(invitation(expiresIn: 3 * 3600)).validityText(now: now) == "Valid for 3 more hours")
        let expired = InvitationReview(invitation(expiresIn: -1))
        #expect(expired.validity(now: now).isExpired)
        #expect(expired.validityText(now: now).hasPrefix("Expired."))
        #expect(InvitationReview(invitation(expiresIn: 0)).validity(now: now).isExpired)
    }

    @Test func invitationCandidateChoice() {
        // swiftlint:disable:next large_tuple
        let cases: [(name: String, texts: [String], accepts: (String) -> Bool, expected: InvitationCandidates.Choice)] = [
            ("one among unrelated", ["https://example.test/menu", "WIFI:S:guest;;", "invite-a"],
             { $0.hasPrefix("invite") }, .one("invite-a")),
            ("same code twice", ["invite-a", " invite-a\n", "poster"], { $0.contains("invite") }, .one("invite-a")),
            ("two, in the order found", ["invite-b", "poster", "invite-a"], { $0.hasPrefix("invite") }, .several(["invite-b", "invite-a"])),
            ("no codes", [], { _ in true }, .none),
            ("only unrelated", ["a", "b"], { _ in false }, .unrelated(count: 2))
        ]
        for (name, texts, accepts, expected) in cases {
            #expect(InvitationCandidates.choose(from: texts, accepts: accepts) == expected, "\(name)")
        }
    }
}
