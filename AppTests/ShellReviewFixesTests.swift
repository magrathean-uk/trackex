import CoreLocation
import Foundation
import Testing
import TrackexCore
import TrackexUI
import VisionKit
@testable import Trackex

/// The hub's complete answer: without a confirmed time the headline still says "Checking history".
private let hubFresh = HistoryFreshness(
    origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), lastConfirmedAt: Date(timeIntervalSince1970: 1_800_000_000))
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

    /// #161: an empty phone queue with a current history read says nothing about the watch, so points the watch
    /// holds keep the headline from saying all is up to date.
    @Test func pointsTheWatchHoldsAreNotCalledUpToDate() {
        let quiet = OutboxStatus()
        let held = StatusHeadline(quiet, history: hubFresh, watchBatchesWaiting: 2)
        #expect(held.title == "Points waiting from the watch" && held.short == "Waiting" && held.tone == .pending)
        #expect(StatusHeadline(quiet, history: hubFresh, watchBatchesWaiting: 0).title == "Up to date")
        #expect(StatusHeadline(quiet, history: hubFresh, watchBatchesWaiting: nil).tone == .ok, "no watch, or unknown")
        // The phone's own waiting, held-back and saved-history states keep their wording.
        #expect(StatusHeadline(OutboxStatus(pendingPoints: 4), history: hubFresh, watchBatchesWaiting: 2).title == "4 points waiting")
        #expect(StatusHeadline(OutboxStatus(quarantinedPoints: 3), history: hubFresh, watchBatchesWaiting: 2).short == "Not sent")
        #expect(StatusHeadline(quiet, history: savedCopy, watchBatchesWaiting: 2).title == "Hub unreachable")
        #expect(StatusHeadline(StatusInputs(outbox: quiet, history: hubFresh, location: nil, watchBatchesWaiting: 2)).cause == .waiting)
    }

    /// Item 3: the Upload details row shows one or two words; the page header and VoiceOver keep the title.
    @Test func theUploadRowWordsAreShort() {
        let cases: [(StatusHeadline, String)] = [
            (StatusHeadline(OutboxStatus(), history: hubFresh), "Up to date"),
            (StatusHeadline(OutboxStatus(pendingPoints: 4), history: hubFresh), "Waiting"),
            (StatusHeadline(OutboxStatus(pendingDeletions: 1), history: hubFresh), "Waiting"),
            (StatusHeadline(OutboxStatus(quarantinedPoints: 3), history: hubFresh), "Not sent"),
            (StatusHeadline(OutboxStatus(), history: savedCopy), "Offline"),
            (StatusHeadline(OutboxStatus(), history: HistoryFreshness(
                origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), cause: .slow)), "Catching up"),
            (StatusHeadline(OutboxStatus(), history: savedCopy, pairingLoss: .notPaired), "Not paired"),
            (StatusHeadline(OutboxStatus(), history: savedCopy, pairingLoss: .expiredOrRevoked), "Pair again"),
            (StatusHeadline(nil, history: nil), "Checking"),
            (StatusHeadline(OutboxStatus(), history: nil), "Checking"),
            (StatusHeadline(OutboxStatus(), history: hubFresh, stopped: .locationOff), "Stopped"),
            (StatusHeadline(OutboxStatus(), history: hubFresh, notificationsAllowed: false), "Alerts off")
        ]
        for (headline, short) in cases {
            #expect(headline.short == short, "\(headline.title)")
            #expect(headline.short.count <= 11, "\(headline.short) fits beside its title")
        }
        #expect(StatusHeadline(OutboxStatus(), history: hubFresh).title == "Up to date")
    }

    /// Until the map reports, a read that ended with nothing says so; it is no longer called checking.
    @Test func aFailedHistoryReadIsNotCalledChecking() {
        let away = StatusHeadline(OutboxStatus(), history: nil, historyFailure: .unreachable)
        #expect(away.title == "Hub unreachable" && away.short == "Offline")
        #expect(StatusHeadline(OutboxStatus(), history: nil, historyFailure: .recoveryHeld).short == "History held")
        #expect(StatusHeadline(OutboxStatus(), history: hubFresh, historyFailure: .unreachable).title == "Up to date")
    }

    @Test func sendAgainIsOffWhenOnlyPointsOfADeletedAreaAreHeld() {
        let area = OutboxStatus(
            pendingPoints: 4, quarantinedOperations: 1, quarantinedPoints: 4, quarantineReasons: [OutboxStatus.deletedAreaCode],
            deletedAreaPoints: 4)
        #expect(!SyncText.canSendAgain(area), "none of them is ever sent, so the button would do nothing")
        let mixed = OutboxStatus(pendingPoints: 6, quarantinedOperations: 2, quarantinedPoints: 6, deletedAreaPoints: 4)
        #expect(SyncText.canSendAgain(mixed) && SyncText.sendAgainLabel(mixed) == "Send 2 points again")
        let undo = OutboxStatus(quarantinedOperations: 2, quarantinedPoints: 4, deletedAreaPoints: 4, quarantinedUndos: 1)
        #expect(SyncText.canSendAgain(undo) && SyncText.sendAgainLabel(undo) == "Send the unsent uploads again")
    }

    @Test func theUploadReadings() {
        #expect(SyncText.canSendAgain(OutboxStatus(quarantinedPoints: 2)))
        #expect(!SyncText.canSendAgain(OutboxStatus(quarantinedOperations: 1)))
        #expect(SyncText.canSendAgain(OutboxStatus(quarantinedOperations: 1, quarantinedUndos: 1)), "an import undo has no points")
        #expect(SyncText.operations(1) == "1 operation" && SyncText.operations(nil) == "Unavailable")
    }

    /// N7: the Upload details row carries the count it is about, and only when that count is not zero.
    @Test func theUploadRowCarriesItsCount() {
        func value(_ status: OutboxStatus) -> String {
            SyncText.uploadRowValue(status, headline: StatusHeadline(status, history: hubFresh))
        }
        #expect(value(OutboxStatus()) == "Up to date")
        #expect(value(OutboxStatus(pendingPoints: 1_204)) == "\(1_204.formatted()) waiting")
        #expect(value(OutboxStatus(pendingDeletions: 1)) == "1 deletion waiting")
        #expect(value(OutboxStatus(quarantinedPoints: 3)) == "3 not sent")
        #expect(value(OutboxStatus(quarantinedOperations: 1)) == "Not sent")
        #expect(SyncText.uploadRowValue(nil, headline: StatusHeadline(nil, history: nil)) == "Checking")
    }

    /// A6: the address breaks only after a separator, never inside a number.
    @Test func theHubAddressWrapsAtSeparators() {
        let wrapped = SettingsText.wrappableAddress("https://10.66.0.1:8443")
        #expect(wrapped.replacingOccurrences(of: "\u{200B}", with: "") == "https://10.66.0.1:8443")
        #expect(wrapped.contains("10.\u{200B}66") && !wrapped.contains("1\u{200B}0"))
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

    @MainActor @Test func addZoneHereNeedsARealPlace() {
        let here = Coordinate(latitude: 10, longitude: 20)
        #expect(!ZoneEditorView.canAddZoneHere(start: nil, centre: here, movedByOwner: false))
        #expect(!ZoneEditorView.canAddZoneHere(start: nil, centre: nil, movedByOwner: true))
        #expect(ZoneEditorView.canAddZoneHere(start: nil, centre: here, movedByOwner: true))
        #expect(ZoneEditorView.canAddZoneHere(start: here, centre: nil, movedByOwner: false))
    }
}
