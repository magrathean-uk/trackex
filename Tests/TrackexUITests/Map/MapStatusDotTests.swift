import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@Suite("Map status dot")
struct MapStatusDotTests {
    private let hub = HistoryFreshness(origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_700_000_000))
    private let saved = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_700_000_000))

    private func state(
        _ outbox: OutboxStatus? = OutboxStatus(), history: HistoryFreshness? = nil,
        notifications: Bool = true, tracking: Bool = true
    ) -> MapStatusDotState {
        MapStatusDotState(MapStatusInputs(
            outbox: outbox, history: history ?? hub, notificationsAllowed: notifications, trackingRuns: tracking))
    }

    @Test("Hidden only when every condition holds")
    func hidden() {
        let healthy = state(OutboxStatus(lastUploadAt: Date()))
        #expect(healthy.level == .hidden)
        #expect(healthy.waitingCount == nil)
        #expect(healthy.accessibilityLabel.isEmpty)
        #expect(MapStatusDotState(MapStatusInputs()).level == .hidden)
    }

    @Test("Amber for waiting upload, pending deletion, cached map or notifications off")
    func pending() {
        #expect(state(OutboxStatus(pendingPoints: 4, queuedOperations: 1)).level == .pending)
        #expect(state(OutboxStatus(queuedOperations: 1)).level == .pending)
        #expect(state(OutboxStatus(queuedOperations: 1, pendingDeletions: 1)).level == .pending)
        #expect(state(OutboxStatus(pendingDeletions: 1)).level == .pending)
        #expect(state(history: saved).level == .pending)
        #expect(state(notifications: false).level == .pending)
    }

    @Test("Red when points are quarantined or tracking stopped, over any amber cause")
    func error() {
        #expect(state(OutboxStatus(quarantinedOperations: 1, quarantinedPoints: 3)).level == .error)
        #expect(state(OutboxStatus(quarantinedOperations: 1)).level == .error)
        #expect(state(tracking: false).level == .error)
        let both = state(
            OutboxStatus(pendingPoints: 312, quarantinedPoints: 3), history: saved, notifications: false, tracking: false)
        #expect(both.level == .error)
    }

    @Test("The waiting count shows only while the hub is unreachable")
    func waitingCount() {
        #expect(state(OutboxStatus(pendingPoints: 312, queuedOperations: 1), history: saved).waitingCount == 312)
        #expect(state(OutboxStatus(pendingPoints: 312, queuedOperations: 1)).waitingCount == nil)
        #expect(state(history: saved).waitingCount == nil)
    }

    @Test("A slow hub is read as catching up, not unreachable")
    func catchingUp() {
        let slow = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_700_000_000), cause: .slow)
        let dot = state(OutboxStatus(pendingPoints: 5, queuedOperations: 1), history: slow)
        #expect(dot.accessibilityLabel == "5 points waiting, hub catching up")
        #expect(dot.level == .pending)
        #expect(slow.hubIsCatchingUp)
        #expect(!saved.hubIsCatchingUp)
    }

    @Test("A lost pairing is named, not read as an unreachable hub")
    func pairingCause() {
        for (cause, phrase) in [(HistoryCacheCause.notPaired, "not paired"), (.unauthorized, "pairing expired"),
                                (.pinMismatch, "hub certificate changed")] {
            let lost = HistoryFreshness(origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_700_000_000), cause: cause)
            #expect(state(OutboxStatus(pendingPoints: 2, queuedOperations: 1), history: lost).accessibilityLabel
                == "2 points waiting, \(phrase)")
        }
    }

    @Test("VoiceOver reads the state in words")
    func accessibility() {
        #expect(state(OutboxStatus(pendingPoints: 312, queuedOperations: 1), history: saved).accessibilityLabel
            == "312 points waiting, hub unreachable")
        #expect(state(OutboxStatus(quarantinedOperations: 1, quarantinedPoints: 3)).accessibilityLabel
            == "3 points held back")
        #expect(state(OutboxStatus(pendingPoints: 1, queuedOperations: 2, pendingDeletions: 1)).accessibilityLabel
            == "1 point waiting, 1 deletion pending")
        #expect(state(OutboxStatus(queuedOperations: 1)).accessibilityLabel == "Upload waiting")
        #expect(state(notifications: false, tracking: false).accessibilityLabel
            == "Tracking stopped, notifications off")
        #expect(state(OutboxStatus(pendingDeletions: 2)).accessibilityLabel == "2 deletions pending")
    }
}
