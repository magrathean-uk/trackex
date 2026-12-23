import CoreGraphics
import Foundation
import ImageIO
import Testing
import TrackexCore
import TrackexHubClient
import UniformTypeIdentifiers

@testable import Trackex

/// The B6 review's medium findings and the hub's pairing back-off: each test failed before its fix.
@Suite @MainActor struct B6ReviewFixesTests {
    private let pin = String(repeating: "9f", count: 32)
    private var line: String {
        #"{"hub_url":"https://192.0.2.7:8443","tls_pin":""# + pin
            + #"","code":"Q2hhbmdlTWVJbkFUZXN0MDE","expires_at":"2026-06-16T11:00:00Z"}"#
    }
    private let before = Date(timeIntervalSince1970: 1_780_000_000)

    // MARK: Invitation input

    @Test func aValidInvitationPaddedPastTheCeilingIsRefused() throws {
        _ = try InvitationInput.parse(line, now: before)
        let padded = line + String(repeating: " ", count: 1_048_576)
        #expect(throws: InvitationInput.Failure.tooLong) { try InvitationInput.parse(padded, now: before) }
        #expect(!InvitationInput.isInvitation(padded))
        #expect(InvitationInput.intake(padded, now: before) == .unrecognised(.tooLong))
    }

    @Test func anInvitationRepeatingAMemberIsUnrecognised() {
        let repeated = line.replacingOccurrences(of: "{", with: #"{"hub_url":"https://203.0.113.9:8443","#)
        #expect(InvitationInput.intake(repeated, now: before) == .unrecognised(.unreadable))
    }

    @Test func aPhotoOverTheByteOrPixelCeilingIsRefusedBeforeDecoding() async throws {
        let big = Data(count: InvitationInput.maxPhotoBytes + 1)
        await #expect(throws: InvitationInput.Failure.photoTooLarge) { try await invitationChoice(inPhoto: big) }
        // 8000 x 8000 = 64 MP, a small PNG of one colour.
        let huge = try png(width: 8000, height: 8000)
        #expect(huge.count < InvitationInput.maxPhotoBytes)
        await #expect(throws: InvitationInput.Failure.photoTooLarge) { try await invitationChoice(inPhoto: huge) }
        let blank = try png(width: 64, height: 64)
        #expect(try await invitationChoice(inPhoto: blank) == .none)
    }

    @Test func aSlowPhotoNeverReplacesANewerInput() {
        var turns = InvitationInputTurn()
        let photo = turns.next()
        #expect(turns.isCurrent(photo))
        _ = turns.next() // a paste while the photo loads
        #expect(!turns.isCurrent(photo))
    }

    private func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: Pairing messages

    @Test func theHubsPairingBackOffAsksToWaitAMinute() {
        let tooMany = HubError.rejected(status: 429, code: "too_many_attempts", message: "slow down")
        #expect(PairingMessage.text(for: tooMany) == "Too many attempts. Wait a minute and try again.")
    }

    @Test func aDeniedLocalNetworkGetsItsSettingsGuidanceOnConnect() async {
        let local = await PairingFailureAdvice.resolve(HubError.unreachable, hubHost: "192.168.1.20", localNetworkDenied: { true })
        #expect(local.opensSettings)
        #expect(local.message.contains("Local Network"))
        let allowed = await PairingFailureAdvice.resolve(HubError.unreachable, hubHost: "192.168.1.20", localNetworkDenied: { false })
        #expect(!allowed.opensSettings && allowed.message == PairingMessage.text(for: HubError.unreachable))
        let remote = await PairingFailureAdvice.resolve(HubError.unreachable, hubHost: "hub.example.org", localNetworkDenied: { true })
        #expect(!remote.opensSettings, "the probe is only for a hub on the local network")
    }

    // MARK: Local Network purpose string

    @Test func theLocalNetworkPurposeSaysTheAppLooksForTheHub() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let services = info["NSBonjourServices"] as? [String] ?? []
        let purpose = try #require(info["NSLocalNetworkUsageDescription"] as? String)
        if !services.isEmpty {
            #expect(purpose.contains("local network") && purpose.contains("looks for it"), "the string discloses the browse")
            #expect(!purpose.contains("does not look"))
        }
    }

    // MARK: Map

    @Test func theMapShowsThePairCardWhileUnpairedOutsideSampleData() {
        #expect(MapPairCard.isShown(loss: .notPaired, sampleData: false))
        #expect(MapPairCard.isShown(loss: .expiredOrRevoked, sampleData: false))
        #expect(!MapPairCard.isShown(loss: nil, sampleData: false))
        #expect(!MapPairCard.isShown(loss: .notPaired, sampleData: true))
    }

    @Test func anUpgradeFromBuild13OpensOnTheMapTabOnce() {
        let defaults = freshDefaults()
        defaults.set(true, forKey: ShellRouter.finishedKey)
        defaults.set(AppTab.days.rawValue, forKey: AppTab.storageKey)
        _ = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        #expect(defaults.string(forKey: AppTab.storageKey) == AppTab.map.rawValue, "the upgrade opens on Map")
        defaults.set(AppTab.days.rawValue, forKey: AppTab.storageKey)
        _ = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        #expect(defaults.string(forKey: AppTab.storageKey) == AppTab.days.rawValue, "only once")
    }

    @Test func finishingFirstRunLandsOnTheMapTab() {
        let defaults = freshDefaults()
        defaults.set(AppTab.settings.rawValue, forKey: AppTab.storageKey)
        let router = ShellRouter(hub: ScriptedHub(state: .unpaired), defaults: defaults)
        #expect(defaults.string(forKey: AppTab.storageKey) == AppTab.settings.rawValue, "not finished yet: untouched")
        router.finishOnboarding()
        #expect(defaults.string(forKey: AppTab.storageKey) == AppTab.map.rawValue)
    }
}
