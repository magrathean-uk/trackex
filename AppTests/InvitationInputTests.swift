import CoreImage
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

    @Test func theConfirmationCardShowsTheHostAndTheFirstHalfOfTheFingerprint() throws {
        let invitation = try InvitationInput.parse(line, now: before)
        let summary = InvitationSummary(invitation)
        #expect(summary.host == "192.0.2.7:8443")
        #expect(summary.fingerprintPrefix == String(repeating: "9F ", count: 16) + "\u{2026}")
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

    @Test func theHubSetupPageSendsTheComputerTheGuideAndNamesTheOneCommand() {
        let text = HubSetupCopy.allText.joined(separator: " ")
        #expect(text.contains("pipx install trackex-hub") && text.contains("trackex-hub setup"))
        #expect(HubSetupCopy.setupLink.absoluteString == "https://magrathean.uk/solutions/trackex/docs/getting-started/")
    }

    // MARK: One candidate rule for photos (#291)

    /// A picture holding each synthetic code side by side, with a quiet margin round every code.
    private func picture(holding messages: [String]) throws -> Data {
        var canvas = CIImage(color: CIColor.white).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        var x: CGFloat = 40
        var height: CGFloat = 0
        for message in messages {
            let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
            filter.setValue(Data(message.utf8), forKey: "inputMessage")
            let code = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 6, y: 6))
            canvas = code.transformed(by: CGAffineTransform(translationX: x - code.extent.minX, y: 40)).composited(over: canvas)
            x += code.extent.width + 80
            height = max(height, code.extent.height)
        }
        let area = CGRect(x: 0, y: 0, width: x, height: height + 80)
        canvas = canvas.composited(over: CIImage(color: CIColor.white)).cropped(to: area)
        return try #require(CIContext().pngRepresentation(
            of: canvas, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()))
    }

    @Test func aPhotoWithOneInvitationAmongUnrelatedCodesSelectsTheInvitation() async throws {
        let png = try picture(holding: ["https://example.test/menu", line])
        #expect(try await invitationChoice(inPhoto: png) == .one(line))
    }

    @Test func aPhotoWithTwoInvitationsAsksForAChoiceInsteadOfPickingOne() async throws {
        let other = line.replacingOccurrences(of: "192.0.2.7", with: "192.0.2.8")
        let png = try picture(holding: [line, other])
        guard case let .several(found) = try await invitationChoice(inPhoto: png) else {
            Issue.record("two invitations should ask")
            return
        }
        #expect(Set(found) == [line, other])
    }

    @Test func aPhotoOfOnlyUnrelatedCodesSaysSoAndCanBeRetried() async throws {
        let png = try picture(holding: ["https://example.test/menu"])
        #expect(try await invitationChoice(inPhoto: png) == .unrelated(count: 1))
        #expect(InvitationInput.Failure.noInvitation.description.contains("Choose the right photo or paste"))
    }
}
