import CoreLocation
import Foundation
import Testing
import TrackexCore
import TrackexUI
import VisionKit
@testable import Trackex

private let hubFresh = HistoryFreshness(origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))
private let savedCopy = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))

/// A history reader whose track reads come from the saved copy for `cause`.
private struct CausedHistory: HistoryReading {
    let cause: HistoryCacheCause

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        HistoryValue(value: [], origin: .cache, fetchedAt: .distantPast, cacheCause: cause)
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        HistoryValue(value: DayDetail(date: date, points: []), origin: .cache, fetchedAt: .distantPast, cacheCause: cause)
    }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        HistoryValue(
            value: TrackSet(period: period, level: level, days: []), origin: .cache,
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), cacheCause: cause)
    }

    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
}

@Suite struct SyncHeadlineAgreementTests {
    @Test func aLostPairingIsNotCalledAnUnreachableHub() {
        let quiet = OutboxStatus()
        let lost = SyncHeadline(quiet, history: savedCopy, pairingLoss: .expiredOrRevoked)
        #expect(lost.title == "Pairing expired" && lost.tone == .pending)
        #expect(SyncHeadline(quiet, history: savedCopy, pairingLoss: .notPaired).title == "Not paired")
        #expect(SyncHeadline(quiet, history: savedCopy, pairingLoss: .certificateChanged).title == "Hub certificate changed")
        #expect(SyncHeadline(quiet, history: savedCopy).title == "Hub unreachable")
        // Stopped tracking and held-back points are still more pressing.
        #expect(SyncHeadline(quiet, history: savedCopy, stopped: .locationOff, pairingLoss: .notPaired).title == "Tracking stopped")
        #expect(SyncHeadline(OutboxStatus(quarantinedPoints: 2), history: savedCopy, pairingLoss: .notPaired).tone == .error)
    }

    @Test func aSlowHubIsNotCalledUnreachable() {
        let slow = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), cause: .slow)
        #expect(SyncHeadline(OutboxStatus(), history: slow).title == "Hub catching up")
        #expect(SyncText.mapNote(history: slow) == "Showing saved history while the hub catches up.")
        #expect(SyncText.mapNote(history: slow, pairingLoss: .notPaired) == "Showing saved history.")
    }

    @Test func theRecorderPassesTheCacheCauseOn() async throws {
        let box = await HistoryFreshnessBox()
        let base = CausedHistory(cause: .slow)
        let recorder = HistoryFreshnessRecorder(base: base, box: box)
        _ = try await recorder.tracks(period: .all, level: 0)
        let recorded = await box.value
        #expect(recorded?.cause == .slow)
        #expect(recorded?.hubIsCatchingUp == true)
    }

    @Test func aLostPairingNeverSaysTheHubIsUnreachable() {
        #expect(SyncText.mapNote(history: savedCopy) == "Showing saved history, hub unreachable.")
        #expect(SyncText.mapNote(history: savedCopy, pairingLoss: .notPaired) == "Showing saved history.")
        #expect(SyncText.caption(OutboxStatus(), stopMessage: nil, pairingLoss: .expiredOrRevoked) == PairingLoss.expiredOrRevoked.cardText)
        #expect(SyncText.caption(OutboxStatus(), stopMessage: "Location is off", pairingLoss: .notPaired) == "Location is off")
    }

    @Test func theHeadlineIsGreenOnlyWhenTheDotIsHidden() {
        let quiet = OutboxStatus()
        let refused = SyncHeadline(quiet, history: hubFresh, notificationsAllowed: false)
        #expect(refused.title == "Notifications are off" && refused.tone == .pending)
        #expect(SyncHeadline(quiet, history: hubFresh, notificationsAllowed: true).tone == .ok)
        // Location never answered: the dot is red, so the headline says tracking stopped.
        let unasked = SyncHeadline(quiet, history: hubFresh, trackingStopped: true)
        #expect(unasked.title == "Tracking stopped" && unasked.tone == .error)
        // Something waiting is still more pressing than the notification note.
        #expect(SyncHeadline(OutboxStatus(pendingPoints: 4), history: hubFresh, notificationsAllowed: false).title == "4 points waiting")
    }

    @Test func everyHeadlineStateMatchesTheDotLevel() {
        let statuses = [OutboxStatus(), OutboxStatus(pendingPoints: 3), OutboxStatus(quarantinedPoints: 1)]
        for status in statuses {
            for history in [nil, hubFresh, savedCopy] {
                for notifications in [true, false] {
                    for running in [true, false] {
                        let dot = MapStatusDotState(MapStatusInputs(
                            outbox: status, history: history, notificationsAllowed: notifications, trackingRuns: running))
                        let headline = SyncHeadline(
                            status, history: history, trackingStopped: !running, notificationsAllowed: notifications)
                        if headline.tone == .ok { #expect(dot.level == .hidden) }
                        if dot.level == .error { #expect(headline.tone == .error) }
                    }
                }
            }
        }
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
