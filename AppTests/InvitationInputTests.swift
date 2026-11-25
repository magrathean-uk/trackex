import Foundation
import Testing
import TrackexCore
import TrackexHubClient

@testable import Trackex

/// First run's Connect page: what pasted or scanned text amounts to, what the confirmation card shows, and the
/// pairing words that no longer assume WireGuard. (The suite named `InvitationInputTests` in AppTests.swift
/// covers `parse`.)
@Suite struct InvitationIntakeTests {
    private let pin = String(repeating: "9f", count: 32)
    private var line: String {
        #"{"hub_url":"https://192.0.2.7:8443","tls_pin":""# + pin
            + #"","code":"Q2hhbmdlTWVJbkFUZXN0MDE","expires_at":"2026-06-16T11:00:00Z"}"#
    }
    private let before = Date(timeIntervalSince1970: 1_780_000_000) // 2026-05-28
    private let after = Date(timeIntervalSince1970: 1_790_000_000)

    @Test func aCurrentInvitationIsReadyToConfirm() throws {
        guard case let .ready(invitation) = InvitationInput.intake("  \(line)\n", now: before) else {
            Issue.record("a current invitation should be ready")
            return
        }
        #expect(invitation.code == "Q2hhbmdlTWVJbkFUZXN0MDE")
    }

    @Test func anExpiredInvitationAsksForAFreshOneRatherThanFailing() {
        #expect(InvitationInput.intake(line, now: after) == .expired)
    }

    @Test func anythingElseIsUnrecognisedAndNeverExpired() {
        #expect(InvitationInput.intake("https://example.com/poster", now: before) == .unrecognised(.unreadable))
        #expect(InvitationInput.intake("WIFI:T:WPA;S:cafe;P:secret;;", now: before) == .unrecognised(.unreadable))
        #expect(InvitationInput.intake("  ", now: before) == .unrecognised(.empty))
    }

    @Test func theConfirmationCardShowsTheHostAndTheStartOfTheFingerprint() throws {
        let invitation = try InvitationInput.parse(line, now: before)
        let summary = InvitationSummary(invitation)
        #expect(summary.host == "192.0.2.7:8443")
        #expect(summary.fingerprintPrefix == "9F 9F 9F 9F \u{2026}")
        #expect(InvitationSummary.fingerprintPrefix(of: "6b2f91c4aabbcc") == "6B 2F 91 C4 \u{2026}")
        let named = InvitationSummary(hubURL: URL(string: "https://hub.example")!, tlsPin: pin)
        #expect(named.host == "hub.example")
    }

    @Test func pairingWordsDoNotAssumeWireGuard() {
        let unreachable = PairingMessage.text(for: HubError.unreachable)
        #expect(!unreachable.contains("Check that WireGuard is connected"))
        #expect(unreachable.contains("same network") && unreachable.contains("Tailscale or WireGuard"))
        #expect(PairingMessage.cameraRestricted.contains("photo"))
        #expect(InvitationInput.Failure.expired.description == "This invitation has expired. Create a new one on your hub.")
    }

    @Test func theHubSetupCopyNamesTheCommandsTheHubHasToday() {
        let commands = (HubSetupCopy.start + HubSetupCopy.invite).map(\.command)
        #expect(commands.contains { $0.hasSuffix(" serve") })
        #expect(HubSetupCopy.invite.allSatisfy { $0.command.hasSuffix(" invite") })
        #expect(HubSetupCopy.guide.contains { $0.detail.contains("Tailscale or WireGuard") })
    }
}
