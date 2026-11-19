import Foundation
import Testing
import TrackexWatchSync

/// The watch screen's words, the phone's Watch screen and the complication's restart check, from the apps'
/// linked sources. Synthetic data only.
@Suite struct WatchUITests {
    private let now = Date(timeIntervalSince1970: 1_781_604_000)

    private func status(_ state: WatchState, _ mode: WatchMode = .a, blocked: WatchStatus.Blocked? = nil) -> WatchStatus {
        WatchStatus(state: state, mode: mode, blocked: blocked)
    }

    // MARK: Blocked

    @Test func locationRefusedAndPreciseOffAreOneBlockedStatus() {
        #expect(WatchStatus.Blocked(status: "denied", reducedAccuracy: false) == .locationOff)
        #expect(WatchStatus.Blocked(status: "restricted", reducedAccuracy: true) == .locationOff)
        #expect(WatchStatus.Blocked(status: "always", reducedAccuracy: true) == .preciseOff)
        #expect(WatchStatus.Blocked(status: "always", reducedAccuracy: false) == nil)
        #expect(WatchStatus.Blocked(status: "not_determined", reducedAccuracy: false) == nil)
    }

    @Test func blockedReplacesTheStateWordGlyphAndColourWhileArmed() {
        let blocked = status(.dormant, blocked: .locationOff)
        #expect(blocked.label == "Location off" && blocked.glyph == "location.slash" && blocked.tone == .error)
        #expect(status(.full, blocked: .preciseOff).label == "Precise off")
        #expect(blocked.blocked?.fix == "Allow location in Settings")
        #expect(status(.full, blocked: .preciseOff).blocked?.fix == "Turn on Precise Location")
        #expect(blocked.complicationText == "Location off")
    }

    @Test func blockedIsNotShownWhenNothingIsPromised() {
        #expect(status(.idle, blocked: .locationOff).label == "Not armed")
        #expect(status(.stopped, blocked: .locationOff).label == "Stopped")
        #expect(status(.needsReArm, blocked: .locationOff).label == "Re-arm")
    }

    @Test func theCaptionNamesTheFixInsteadOfThePhoneLine() {
        let blocked = status(.dormant, blocked: .locationOff)
        let line = WatchCaption.firstLine(status: blocked, absent: false, checking: false, lastHeard: now, now: now)
        #expect(line == "Allow location in Settings")
    }

    @Test func theControlSaysWhatItDoesToVoiceOver() {
        #expect(status(.dormant).controlAccessibilityLabel == "Stop tracking")
        #expect(status(.idle).controlAccessibilityLabel == "Turn on tracking")
        #expect(status(.idle, .b).controlAccessibilityLabel == "Turn on tracking")
        #expect(status(.needsReArm).controlAccessibilityLabel == "Re-arm tracking")
    }

    @Test func startingAndArmingShareOneNameOnTheButton() {
        #expect(status(.idle).controlTitle == "Turn on tracking")
        #expect(status(.stopped, .b).controlTitle == "Turn on tracking")
        #expect(status(.needsReArm).controlTitle == "Re-arm")
        #expect(status(.dormant).controlTitle == "Stop")
    }

    // MARK: Phone line

    private func phone(
        _ status: WatchStatus, absent: Bool, checking: Bool = false, lastHeard: Date? = nil, far: Bool = false
    ) -> String {
        WatchCaption.phone(status: status, absent: absent, checking: checking, lastHeard: lastHeard, far: far, now: now)
    }

    @Test func aPhoneThatAnsweredFromFarAwayIsSaidToBeElsewhere() {
        #expect(phone(status(.full), absent: true, lastHeard: now, far: true) == "Phone is elsewhere")
        #expect(phone(status(.zoneSleep), absent: true, lastHeard: now, far: true) == "Phone is elsewhere")
        // Only while the watch tracks because of it.
        #expect(phone(status(.dormant), absent: false, lastHeard: now, far: true) == "Phone with you")
        #expect(phone(status(.full, .b), absent: true, lastHeard: now, far: true).hasPrefix("No word from phone since "))
        // Without the far verdict the older line stands.
        #expect(phone(status(.full), absent: true, lastHeard: now) == "Phone left behind")
    }

    @Test func phoneLeftBehindOnlyWhileTrackingBecauseOfIt() {
        #expect(phone(status(.full), absent: true, lastHeard: now) == "Phone left behind")
        #expect(phone(status(.zoneSleep), absent: true, lastHeard: now) == "Phone left behind")
        // Tracking after a press under B is not because of the phone.
        #expect(phone(status(.full, .b), absent: true, lastHeard: now).hasPrefix("No word from phone since "))
    }

    @Test func aQuietPhoneWhileDormantIsNotSaidToBeLeftBehind() {
        let quiet = phone(status(.dormant), absent: true, lastHeard: now.addingTimeInterval(-600))
        #expect(quiet.hasPrefix("No word from phone since "))
        #expect(phone(status(.dormant), absent: true) == "No word from phone")
    }

    @Test func aPendingPresenceCheckIsSaidInPlainWords() {
        #expect(phone(status(.dormant), absent: true, checking: true, lastHeard: now) == "Checking for phone")
    }

    @Test func aFreshHeartbeatMeansThePhoneIsWithYou() {
        #expect(phone(status(.dormant), absent: false, lastHeard: now) == "Phone with you")
        #expect(phone(status(.dormant), absent: false) == "No word from phone")
    }

    // MARK: Handover

    @Test func handoverCountsEveryPointNotYetAcknowledged() {
        let last = now.addingTimeInterval(-3_600)
        #expect(WatchCaption.handover(waiting: 73, last: last, now: now).hasPrefix("73 waiting · last "))
        #expect(WatchCaption.handover(waiting: 0, last: last, now: now).hasPrefix("All handed over · "))
        #expect(WatchCaption.handover(waiting: 0, last: nil, now: now) == "Never handed over")
        #expect(WatchCaption.handover(waiting: 4, last: nil, now: now) == "4 waiting · none handed over")
    }

    // MARK: Complication restart

    @Test func theSameBootWithinTheToleranceIsNotARestart() {
        let boot = 1_781_000_000.0
        #expect(!ComplicationRestart.needsReArm(state: "dormant", mode: "a", storedBoot: boot, currentBoot: boot + 5))
        #expect(!ComplicationRestart.needsReArm(
            state: "dormant", mode: "a", storedBoot: boot, currentBoot: boot - ComplicationRestart.toleranceSeconds))
    }

    @Test func aDifferentBootShowsReArmForTheArmedStatesUnderA() {
        let boot = 1_781_000_000.0
        for state in ["dormant", "full", "zone-sleep"] {
            #expect(ComplicationRestart.needsReArm(state: state, mode: "a", storedBoot: boot, currentBoot: boot + 40_000))
        }
    }

    @Test func otherStatesAndModesAreNotFlaggedAfterARestart() {
        let boot = 1_781_000_000.0
        for state in ["idle", "stopped", "needs-re-arm"] {
            #expect(!ComplicationRestart.needsReArm(state: state, mode: "a", storedBoot: boot, currentBoot: boot + 40_000))
        }
        #expect(!ComplicationRestart.needsReArm(state: "full", mode: "b", storedBoot: boot, currentBoot: boot + 40_000))
    }

    @Test func noStoredBootTimeClaimsNothing() {
        #expect(!ComplicationRestart.needsReArm(state: "dormant", mode: "a", storedBoot: nil, currentBoot: 1_781_000_000))
        #expect(ComplicationRestart.outcome(state: "full", mode: "b", storedBoot: nil, currentBoot: 1_781_000_000) == .unchanged)
    }

    @Test func aRestartUnderBShowsIdleNotTracking() {
        let boot = 1_781_000_000.0
        for state in ["full", "zone-sleep"] {
            #expect(ComplicationRestart.outcome(state: state, mode: "b", storedBoot: boot, currentBoot: boot + 40_000) == .idle)
            #expect(!ComplicationRestart.needsReArm(state: state, mode: "b", storedBoot: boot, currentBoot: boot + 40_000))
        }
        for state in ["idle", "stopped", "needs-re-arm"] {
            #expect(ComplicationRestart.outcome(state: state, mode: "b", storedBoot: boot, currentBoot: boot + 40_000) == .unchanged)
        }
        // The same boot changes nothing under B either.
        #expect(ComplicationRestart.outcome(state: "full", mode: "b", storedBoot: boot, currentBoot: boot + 5) == .unchanged)
        #expect(ComplicationRestart.outcome(state: "dormant", mode: "a", storedBoot: boot, currentBoot: boot + 40_000) == .reArm)
    }

    @Test func aBootShiftIsTheSameTestInTheRunningApp() {
        let boot = 1_781_000_000.0
        #expect(!ComplicationRestart.hasShifted(storedBoot: boot, currentBoot: boot + ComplicationRestart.toleranceSeconds))
        #expect(ComplicationRestart.hasShifted(storedBoot: boot, currentBoot: boot - 400))
    }

    @Test func theToleranceMatchesTheAppsBootRecord() {
        #expect(ComplicationRestart.toleranceSeconds == BootRecord.toleranceSeconds)
    }

    // MARK: Phone Watch screen

    private func received(_ state: WatchState, lastSeq: Int) -> ReceivedWatchContext {
        ReceivedWatchContext(installID: UUID(), state: state, lastSeq: lastSeq, receivedAt: now)
    }

    @Test func thePhoneScreenSaysTheStateAndHowManyGroupsOfPointsWait() {
        let armed = WatchPhoneStatus(received(.dormant, lastSeq: 9), ackedSeq: 6)
        #expect(armed.stateWord == "Armed" && armed.batchesWaiting == 3 && armed.batchesText == "3 groups of points")
        #expect(!armed.needsReArm)
        #expect(WatchPhoneStatus(received(.full, lastSeq: 4), ackedSeq: 3).batchesText == "1 group of points")
        // None is only what is known: points the watch has not sent are in no group.
        #expect(WatchPhoneStatus(received(.stopped, lastSeq: 4), ackedSeq: 4).batchesText == "None known")
        // An acknowledgement ahead of the last sequence (a reinstalled watch) never shows a negative count.
        #expect(WatchPhoneStatus(received(.idle, lastSeq: 0), ackedSeq: 12).batchesWaiting == 0)
    }

    @Test func anUnreadableAcknowledgementIsUnknownNotAFullBacklog() {
        let unread = WatchPhoneStatus(received(.full, lastSeq: 40), ackedSeq: nil)
        #expect(unread.batchesWaiting == nil && unread.batchesText == "Unknown")
    }

    @Test func anOldContactIsMarkedLastKnownAndWarnsWhenTrackingWasPromised() {
        let armed = WatchPhoneStatus(received(.dormant, lastSeq: 1), ackedSeq: 1)
        let later = now.addingTimeInterval(14 * 3_600 + 60)
        #expect(!armed.isStale(now: now.addingTimeInterval(3_600)))
        #expect(armed.stateText(now: now.addingTimeInterval(3_600)) == "Armed")
        #expect(armed.staleLine(now: now.addingTimeInterval(3_600)) == nil)
        #expect(armed.stateText(now: later) == "Armed, last known")
        #expect(armed.staleLine(now: later) == "No word from the watch for 14 hours. It may not be tracking.")
        // A watch last known to be stopped or idle promised nothing; a restart has its own line.
        #expect(WatchPhoneStatus(received(.stopped, lastSeq: 1), ackedSeq: 1).staleLine(now: later) == nil)
        #expect(WatchPhoneStatus(received(.needsReArm, lastSeq: 1), ackedSeq: 1).staleLine(now: later) == nil)
        #expect(WatchPhoneStatus(received(.full, lastSeq: 1), ackedSeq: 1).staleLine(now: later) != nil)
    }

    @Test func thePhoneScreenFlagsARestartedWatch() {
        let restarted = WatchPhoneStatus(received(.needsReArm, lastSeq: 2), ackedSeq: 2)
        #expect(restarted.needsReArm && restarted.stateWord == "Needs re-arming")
        #expect(restarted.glyph == "exclamationmark.circle.fill")
    }

    @Test func notificationsOffWarnsOnlyWhenArmedAndAlertsUnseen() {
        let off = NotificationAccess(authorization: "denied", alert: "disabled")
        let muted = NotificationAccess(authorization: "authorized", alert: "disabled")
        let on = NotificationAccess(authorization: "authorized", alert: "enabled")
        #expect(NotificationAccess.warns(mode: .a, state: .dormant, access: off))
        #expect(NotificationAccess.warns(mode: .a, state: .needsReArm, access: muted))
        let undecided = NotificationAccess(authorization: "notDetermined", alert: "notSupported")
        #expect(NotificationAccess.warns(mode: .a, state: .full, access: undecided))
        #expect(!NotificationAccess.warns(mode: .a, state: .dormant, access: on))
        #expect(!NotificationAccess.warns(mode: .a, state: .dormant, access: nil))
        #expect(!NotificationAccess.warns(mode: .a, state: .stopped, access: off))
        #expect(!NotificationAccess.warns(mode: .b, state: .full, access: off))
    }

    @Test func notificationsOffReplacesPhoneLineButNotTheLocationFix() {
        let armed = status(.dormant)
        let line = WatchCaption.firstLine(
            status: armed, absent: false, checking: false, lastHeard: now, notificationsOff: true, now: now)
        #expect(line == "Notifications off")
        let blocked = status(.full, blocked: .locationOff)
        let fix = WatchCaption.firstLine(
            status: blocked, absent: false, checking: false, lastHeard: now, notificationsOff: true, now: now)
        #expect(fix == WatchStatus.Blocked.locationOff.fix)
    }
}
