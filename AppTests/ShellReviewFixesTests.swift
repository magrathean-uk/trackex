import CoreLocation
import Foundation
import Testing
import TrackexCore
import TrackexUI
import VisionKit
@testable import Trackex

private let hubFresh = HistoryFreshness(origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
private let savedCopy = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))

@Suite struct StatusHeadlineAgreementTests {
    @Test func aLostPairingIsNotCalledAnUnreachableHub() {
        let quiet = OutboxStatus()
        let lost = StatusHeadline(quiet, history: savedCopy, pairingLoss: .expiredOrRevoked)
        #expect(lost.title == "Pairing expired" && lost.tone == .pending)
        #expect(StatusHeadline(quiet, history: savedCopy, pairingLoss: .notPaired).title == "Not paired")
        #expect(StatusHeadline(quiet, history: savedCopy, pairingLoss: .certificateChanged).title == "Hub certificate changed")
        #expect(StatusHeadline(quiet, history: savedCopy).title == "Hub unreachable")
        // Stopped tracking and held-back points are still more pressing.
        #expect(StatusHeadline(quiet, history: savedCopy, stopped: .locationOff, pairingLoss: .notPaired).title == "Tracking stopped")
        #expect(StatusHeadline(OutboxStatus(quarantinedPoints: 2), history: savedCopy, pairingLoss: .notPaired).tone == .error)
    }

    @Test func aSlowHubIsNotCalledUnreachable() {
        let slow = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), cause: .slow)
        #expect(StatusHeadline(OutboxStatus(), history: slow).title == "Hub catching up")
        #expect(SyncText.mapNote(history: slow) == "Showing saved history while the hub catches up.")
        #expect(SyncText.mapNote(history: slow, pairingLoss: .notPaired) == "Showing saved history.")
    }

    @Test func aLostPairingNeverSaysTheHubIsUnreachable() {
        #expect(SyncText.mapNote(history: savedCopy) == "Showing saved history, hub unreachable.")
        #expect(SyncText.mapNote(history: savedCopy, pairingLoss: .notPaired) == "Showing saved history.")
        #expect(SyncText.caption(OutboxStatus(), stopMessage: nil, pairingLoss: .expiredOrRevoked) == PairingLoss.expiredOrRevoked.cardText)
        #expect(SyncText.caption(OutboxStatus(), stopMessage: "Location is off", pairingLoss: .notPaired) == "Location is off")
    }

    @Test func theHeadlineIsGreenOnlyWhenTheDotIsHidden() {
        let quiet = OutboxStatus()
        let refused = StatusHeadline(quiet, history: hubFresh, notificationsAllowed: false)
        #expect(refused.title == "Notifications are off" && refused.tone == .pending)
        #expect(StatusHeadline(quiet, history: hubFresh, notificationsAllowed: true).tone == .ok)
        // Location never answered: the dot is red, so the headline says tracking stopped.
        let unasked = StatusHeadline(quiet, history: hubFresh, trackingStopped: true)
        #expect(unasked.title == "Tracking stopped" && unasked.tone == .error)
        // Something waiting is still more pressing than the notification note.
        #expect(StatusHeadline(OutboxStatus(pendingPoints: 4), history: hubFresh, notificationsAllowed: false).title == "4 points waiting")
    }

    /// The map's Status cell reads the same decision: a word only for a leading issue that is not a stop.
    @Test func theStatusCellFollowsTheHeadline() {
        let always = LocationSetting(authorisation: .authorizedAlways, accuracy: .fullAccuracy)
        let off = LocationSetting(authorisation: .denied, accuracy: .fullAccuracy)
        func label(_ outbox: OutboxStatus?, history: HistoryFreshness? = hubFresh, location: LocationSetting? = always,
                   loss: PairingLoss? = nil, notifications: Bool = true) -> StatusButtonLabel {
            StatusButtonLabel(StatusInputs(
                outbox: outbox, history: history, location: location, pairingLoss: loss, notificationsAllowed: notifications))
        }
        #expect(label(OutboxStatus()).word == nil && label(OutboxStatus()).symbol == "ellipsis")
        #expect(label(OutboxStatus(quarantinedPoints: 3)).word == "Held back")
        #expect(label(OutboxStatus(quarantinedPoints: 3)).tone == .error)
        #expect(label(OutboxStatus(), loss: .notPaired).word == "Pair")
        #expect(label(OutboxStatus(), history: savedCopy).word == "Saved copy")
        let saved = label(OutboxStatus(pendingPoints: 12, queuedOperations: 1), history: savedCopy)
        #expect(saved.word == "Saved copy \u{00B7} 12" && saved.isSavedCopy)
        #expect(saved.accessibilityValue == "Hub unreachable, 12 points waiting")
        #expect(label(OutboxStatus(pendingPoints: 4)).word == "Waiting")
        #expect(label(OutboxStatus(pendingDeletions: 1)).word == "Waiting")
        #expect(label(OutboxStatus(), notifications: false).word == "Alerts off")
        // A stop has its own row; the cell goes back to the neutral ellipsis.
        let stopped = label(OutboxStatus(quarantinedPoints: 3), location: off)
        #expect(stopped.word == nil && stopped.tone == .neutral && stopped.accessibilityValue.isEmpty)
        // Unknown values stay neutral and never read as a success.
        #expect(label(nil).word == nil)
        #expect(StatusHeadline(StatusInputs(outbox: nil, history: hubFresh, location: always)).title == "Checking the outbox")
        #expect(StatusHeadline(StatusInputs(outbox: OutboxStatus(), history: hubFresh, location: nil)).title == "Checking tracking")
        // A known lost pairing leads even before the outbox has answered.
        #expect(StatusHeadline(StatusInputs(outbox: nil, history: savedCopy, location: always, pairingLoss: .notPaired)).title
            == "Not paired")
    }

    @Test func theUploadReadings() {
        #expect(SyncText.lastUploadReading(nil) == "-")
        #expect(SyncText.lastUploadReading(OutboxStatus()) == "Never")
        #expect(SyncText.canSendAgain(OutboxStatus(quarantinedPoints: 2)))
        #expect(!SyncText.canSendAgain(OutboxStatus(quarantinedOperations: 1)))
        #expect(SyncText.operations(1) == "1 operation" && SyncText.operations(nil) == "-")
        #expect(SyncText.uploadSummary(OutboxStatus(quarantinedOperations: 1), history: hubFresh) == "Held back")
        #expect(SyncText.uploadSummary(OutboxStatus(), history: savedCopy) == "Saved copy")
    }
}

@Suite struct ScannerAndZoneGuardTests {
    private let line = #"{"hub_url":"https://10.8.0.1:8443","tls_pin":""#
        + String(repeating: "9f", count: 32) + #"","code":"Q2hhbmdlTWVJbkFUZXN0MDE","expires_at":"2026-06-16T11:00:00Z"}"#

    @Test func theScannerAcceptsOnlyAnInvitation() {
        #expect(InvitationInput.isInvitation(line))
        #expect(InvitationInput.isInvitation("  \(line)\n"))
        #expect(!InvitationInput.isInvitation("https://example.com/poster"))
        #expect(!InvitationInput.isInvitation("WIFI:T:WPA;S:cafe;P:secret;;"))
        #expect(!InvitationInput.isInvitation(""))
    }

    @Test func aRestrictedCameraIsNotToldToUseSettings() {
        let restricted = PairingMessage.cameraText(for: DataScannerViewController.ScanningUnavailable.cameraRestricted)
        #expect(restricted == PairingMessage.cameraRestricted && !restricted.contains("Settings"))
        let unsupported = PairingMessage.cameraText(for: DataScannerViewController.ScanningUnavailable.unsupported)
        #expect(unsupported.hasPrefix("The camera could not start."))
    }

    @Test func addZoneHereNeedsARealPlace() {
        let here = Coordinate(latitude: 10, longitude: 20)
        #expect(!ZoneEditorView.canAddZoneHere(start: nil, centre: here, movedByOwner: false))
        #expect(!ZoneEditorView.canAddZoneHere(start: nil, centre: nil, movedByOwner: true))
        #expect(ZoneEditorView.canAddZoneHere(start: nil, centre: here, movedByOwner: true))
        #expect(ZoneEditorView.canAddZoneHere(start: here, centre: nil, movedByOwner: false))
    }
}
