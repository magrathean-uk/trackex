import Foundation
import Testing
import TrackexWatchSync

/// The watch screen's words, the phone's Watch screen and the complication's restart check, from the apps'
/// linked sources. Synthetic data only.
@Suite struct WatchUITests {
    private let now = Date(timeIntervalSince1970: 1_781_604_000)

    private func status(_ state: WatchState, blocked: WatchStatus.Blocked? = nil) -> WatchStatus {
        WatchStatus(state: state, blocked: blocked)
    }

    // MARK: Blocked

    @Test func locationRefusedAndPreciseOffAreOneBlockedStatus() {
        #expect(WatchStatus.Blocked(status: "denied", reducedAccuracy: false) == .locationOff)
        #expect(WatchStatus.Blocked(status: "restricted", reducedAccuracy: true) == .locationOff)
        #expect(WatchStatus.Blocked(status: "always", reducedAccuracy: true) == .preciseOff)
        #expect(WatchStatus.Blocked(status: "always", reducedAccuracy: false) == nil)
        // Before the first read nothing is claimed.
        #expect(WatchStatus.Blocked(status: "unknown", reducedAccuracy: false) == nil)
    }

    /// Without a decision about location the watch records nothing, so it is not shown as Armed.
    @Test func anUndecidedPermissionBlocksAnArmedWatch() {
        let undecided = WatchStatus.Blocked(status: "not_determined", reducedAccuracy: false)
        #expect(undecided == .undecided && undecided?.mirrored == "location-undecided")
        let armed = status(.dormant, blocked: undecided)
        #expect(armed.label == "Location not set" && armed.tone == .error)
        #expect(WatchCaption.firstLine(status: armed, absent: false, checking: false, lastHeard: now, now: now)
                == "Allow location to record")
        #expect(status(.idle, blocked: undecided).label == "Tracking off")
    }

    @Test func alwaysRefusedWarnsWhileArmedOrTrackingAndClearsOnceGranted() {
        let blocked = WatchStatus.Blocked(status: "when_in_use", reducedAccuracy: false)
        #expect(blocked == .whileUsing)
        #expect(WatchStatus.Blocked(status: "when_in_use", reducedAccuracy: true) == .whileUsing,
                "While Using wins over precise off, as on the phone")
        for state in [WatchState.dormant, .full, .zoneSleep] {
            let shown = status(state, blocked: blocked)
            #expect(shown.label == "Location limited" && shown.glyph == "location.slash" && shown.tone == .error)
            #expect(WatchCaption.firstLine(status: shown, absent: false, checking: false, lastHeard: now, now: now)
                    == "Choose Always for background tracking")
        }
        #expect(blocked?.mirrored == "while-using")
        let granted = WatchStatus.Blocked(status: "always", reducedAccuracy: false)
        #expect(status(.full, blocked: granted).label == "Tracking")
        #expect(granted?.mirrored == nil, "the complication's blocked key is cleared")
    }

    @Test func blockedReplacesTheStateWordGlyphAndColourWhileArmed() {
        let blocked = status(.dormant, blocked: .locationOff)
        #expect(blocked.label == "Location off" && blocked.glyph == "location.slash" && blocked.tone == .error)
        #expect(status(.full, blocked: .preciseOff).label == "Precise off")
        #expect(blocked.blocked?.fix == "Allow location in Settings")
        #expect(status(.full, blocked: .preciseOff).blocked?.fix == "Turn on Precise Location")
    }

    @Test func blockedIsNotShownWhenNothingIsPromised() {
        #expect(status(.idle, blocked: .locationOff).label == "Tracking off")
        #expect(status(.stopped, blocked: .locationOff).label == "Stopped")
        #expect(status(.needsReArm, blocked: .locationOff).label == "Paused")
        // The screen's title does not repeat its Re-arm button; the complication, with no button, says it
        // (`everyFamilyCarriesTheStateWordsTheWatchScreenUses` checks the widget's own mapping).
        #expect(status(.needsReArm).label != status(.needsReArm).controlTitle)
    }

    @Test func theCaptionNamesTheFixInsteadOfThePhoneLine() {
        let blocked = status(.dormant, blocked: .locationOff)
        let line = WatchCaption.firstLine(status: blocked, absent: false, checking: false, lastHeard: now, now: now)
        #expect(line == "Allow location in Settings")
    }

    @Test func theControlSaysWhatItDoesToVoiceOver() {
        #expect(status(.dormant).controlAccessibilityLabel == "Stop tracking")
        #expect(status(.idle).controlAccessibilityLabel == "Turn On Tracking")
        #expect(status(.needsReArm).controlAccessibilityLabel == "Re-arm tracking")
    }

    @Test func startingAndArmingShareOneNameOnTheButton() {
        #expect(status(.idle).controlTitle == "Turn On Tracking")
        #expect(status(.needsReArm).controlTitle == "Re-arm")
        #expect(status(.dormant).controlTitle == "Stop")
    }

    // MARK: State word

    @Test func aStateTooWideForOneLineBreaksAtTheMiddleSpace() {
        #expect(status(.idle).labelLines == ["Tracking", "off"])
        #expect(status(.full, blocked: .locationOff).labelLines == ["Location", "off"])
        #expect(status(.full, blocked: .whileUsing).labelLines == ["Location", "limited"])
        #expect(status(.zoneSleep).labelLines == ["In a", "zone"])
        #expect(status(.full).labelLines == ["Tracking"], "one word stays one line")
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
        // Without the far verdict the older line stands.
        #expect(phone(status(.full), absent: true, lastHeard: now) == "Phone left behind")
    }

    @Test func phoneLeftBehindOnlyWhileTrackingBecauseOfIt() {
        #expect(phone(status(.full), absent: true, lastHeard: now) == "Phone left behind")
        #expect(phone(status(.zoneSleep), absent: true, lastHeard: now) == "Phone left behind")
    }

    @Test func aQuietPhoneWhileDormantIsNotSaidToBeLeftBehind() {
        let quiet = phone(status(.dormant), absent: true, lastHeard: now.addingTimeInterval(-600))
        #expect(quiet.hasPrefix("Not heard from phone since "))
        #expect(phone(status(.dormant), absent: true) == "Not heard from phone")
    }

    @Test func aPendingPresenceCheckIsSaidInPlainWords() {
        #expect(phone(status(.dormant), absent: true, checking: true, lastHeard: now) == "Checking for phone")
    }

    @Test func aFreshHeartbeatMeansThePhoneIsWithYou() {
        #expect(phone(status(.dormant), absent: false, lastHeard: now) == "Phone with you")
        #expect(phone(status(.dormant), absent: false) == "Not heard from phone")
    }

    // MARK: Handover

    @Test func handoverCountsEveryPointNotYetAcknowledged() {
        let last = now.addingTimeInterval(-3_600)
        #expect(WatchCaption.handover(waiting: 73, last: last, now: now)?.hasPrefix("73 waiting · last ") == true)
        #expect(WatchCaption.handover(waiting: 0, last: last, now: now)?.hasPrefix("All handed over · ") == true)
        #expect(WatchCaption.handover(waiting: 4, last: nil, now: now) == "4 waiting · none handed over")
    }

    /// The caption follows the acknowledgement transition itself: the ledger's time moves only when the phone's
    /// acknowledgement deleted batches, and the caption is read from that time and the waiting count.
    @Test func theHandoverCaptionFollowsTheAcknowledgementTransition() {
        var ledger = HandoverLedger()
        #expect(WatchCaption.handover(waiting: 5, last: ledger.last, now: now) == "5 waiting · none handed over")
        ledger.confirm(deleted: 0, at: now)
        #expect(WatchCaption.handover(waiting: 5, last: ledger.last, now: now) == "5 waiting · none handed over",
                "a context that deleted nothing is no handover")
        ledger.confirm(deleted: 2, at: now)
        #expect(ledger.last == now)
        #expect(WatchCaption.handover(waiting: 3, last: ledger.last, now: now)?.hasPrefix("3 waiting · last ") == true)
        #expect(WatchCaption.handover(waiting: 0, last: ledger.last, now: now)?.hasPrefix("All handed over · ") == true)
        ledger.reset()
        #expect(WatchCaption.handover(waiting: 0, last: ledger.last, now: now) == nil, "a reset forgets the handover")
    }

    /// B10: with nothing waiting and no hand-over yet there is nothing to report, so there is no line. "Never
    /// handed over" read as a fault, and the extra line pushed the button below the fold on a 41 mm watch.
    @Test func noHandoverLineUntilThereIsOneToReport() {
        #expect(WatchCaption.handover(waiting: 0, last: nil, now: now) == nil)
        #expect(WatchCaption.handover(waiting: 0, unsaved: false, last: nil, now: now) == nil)
    }

    /// Issue 83: after a handover the durable queue is empty, then a write fails and recent fixes are only in memory.
    /// The caption must not say everything was handed over until the retry stored them and the phone acknowledged.
    @Test func unsavedFixesWithholdTheAllHandedOverCaption() {
        let last = now.addingTimeInterval(-600)
        let failed = WatchCaption.handover(waiting: 0, unsaved: true, last: last, now: now)
        #expect(failed?.hasPrefix("All handed over") == false && failed == "Recent points not saved yet")
        #expect(WatchCaption.handover(waiting: 3, unsaved: true, last: last, now: now) == failed)
        #expect(WatchCaption.handover(waiting: 3, unsaved: false, last: last, now: now)?.hasPrefix("3 waiting · last ") == true)
        #expect(WatchCaption.handover(waiting: 0, unsaved: false, last: now, now: now)?.hasPrefix("All handed over · ") == true)
    }

    // MARK: Complication restart

    @Test func theSameBootWithinTheToleranceIsNotARestart() {
        let boot = 1_781_000_000.0
        #expect(!ComplicationRestart.needsReArm(state: "dormant", storedBoot: boot, currentBoot: boot + 5))
        #expect(!ComplicationRestart.needsReArm(
            state: "dormant", storedBoot: boot, currentBoot: boot - ComplicationRestart.toleranceSeconds))
    }

    @Test func aDifferentBootShowsReArmForTheArmedStates() {
        let boot = 1_781_000_000.0
        for state in ["dormant", "full", "zone-sleep"] {
            #expect(ComplicationRestart.needsReArm(state: state, storedBoot: boot, currentBoot: boot + 40_000))
        }
    }

    @Test func otherStatesAreNotFlaggedAfterARestart() {
        let boot = 1_781_000_000.0
        for state in ["idle", "stopped", "needs-re-arm"] {
            #expect(!ComplicationRestart.needsReArm(state: state, storedBoot: boot, currentBoot: boot + 40_000))
        }
    }

    @Test func noStoredBootTimeClaimsNothing() {
        #expect(!ComplicationRestart.needsReArm(state: "dormant", storedBoot: nil, currentBoot: 1_781_000_000))
        #expect(ComplicationRestart.outcome(state: "full", storedBoot: nil, currentBoot: 1_781_000_000) == .unchanged)
    }

    @Test func aRestartShowsReArmOnlyForTheArmedStates() {
        let boot = 1_781_000_000.0
        for state in ["idle", "stopped", "needs-re-arm"] {
            #expect(ComplicationRestart.outcome(state: state, storedBoot: boot, currentBoot: boot + 40_000) == .unchanged)
        }
        #expect(ComplicationRestart.outcome(state: "full", storedBoot: boot, currentBoot: boot + 5) == .unchanged)
        #expect(ComplicationRestart.outcome(state: "dormant", storedBoot: boot, currentBoot: boot + 40_000) == .reArm)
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

    @Test func aSilentTrackingWatchIsMarkedLastKnownAndWarns() {
        let later = now.addingTimeInterval(14 * 3_600 + 60)
        for state in [WatchState.full, .zoneSleep] {
            let tracking = WatchPhoneStatus(received(state, lastSeq: 1), ackedSeq: 1)
            #expect(!tracking.isStale(now: now.addingTimeInterval(3_600)))
            #expect(tracking.staleLine(now: now.addingTimeInterval(3_600)) == nil)
            #expect(tracking.stateText(now: later) == "\(tracking.stateWord), last known")
            #expect(tracking.staleLine(now: later) == "Not heard from the watch for 14 hours. It may not be tracking.")
        }
        // A watch last known to be stopped or idle promised nothing; a restart has its own line.
        #expect(WatchPhoneStatus(received(.stopped, lastSeq: 1), ackedSeq: 1).staleLine(now: later) == nil)
        #expect(WatchPhoneStatus(received(.needsReArm, lastSeq: 1), ackedSeq: 1).staleLine(now: later) == nil)
    }

    /// An armed watch sends a context only when its state or counts change, so a healthy one is quiet for
    /// hours: no "last known" and no amber line for it, however old its last report (item 1B).
    @Test func anArmedWatchIsNeverFlaggedForBeingQuiet() {
        let armed = WatchPhoneStatus(received(.dormant, lastSeq: 1), ackedSeq: 1)
        let later = now.addingTimeInterval(14 * 3_600 + 60)
        #expect(!armed.isStale(now: later))
        #expect(armed.stateText(now: later) == "Armed")
        #expect(armed.staleLine(now: later) == nil)
    }

    /// A batch or ping after the last report is word from the watch: it moves "Last heard" and keeps a
    /// tracking watch from being flagged, while "Last report" stays at the last change.
    @Test func laterWordFromTheWatchCountsAsHeardButNotAsAReport() {
        var context = received(.full, lastSeq: 3)
        context.lastWatchInboundAt = now.addingTimeInterval(10 * 3_600)
        let status = WatchPhoneStatus(context, ackedSeq: 3)
        let later = now.addingTimeInterval(14 * 3_600 + 60)
        #expect(status.lastReport == now && status.lastHeard == now.addingTimeInterval(10 * 3_600))
        #expect(!status.isStale(now: later) && status.staleLine(now: later) == nil)
        // A value saved by an older build has no inbound time: heard falls back to the report.
        #expect(WatchPhoneStatus(received(.full, lastSeq: 3), ackedSeq: 3).lastHeard == now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        #expect(status.reportText(now: later, calendar: calendar) != status.heardText(now: later, calendar: calendar))
    }

    /// The Settings row value is the state, qualified like the page's State row (item 1B); the times are on the page.
    @Test func theSettingsRowSaysTheStateAlone() {
        let later = now.addingTimeInterval(14 * 3_600 + 60)
        #expect(WatchPhoneStatus(received(.dormant, lastSeq: 1), ackedSeq: nil).rowText(now: later) == "Armed")
        let silent = WatchPhoneStatus(received(.full, lastSeq: 1), ackedSeq: nil)
        #expect(silent.rowText(now: now) == "Tracking" && silent.rowText(now: later) == "Tracking, last known")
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
        #expect(NotificationAccess.warns(state: .dormant, access: off))
        #expect(NotificationAccess.warns(state: .needsReArm, access: muted))
        let undecided = NotificationAccess(authorization: "notDetermined", alert: "notSupported")
        #expect(NotificationAccess.warns(state: .full, access: undecided))
        #expect(!NotificationAccess.warns(state: .dormant, access: on))
        #expect(!NotificationAccess.warns(state: .dormant, access: nil))
        #expect(!NotificationAccess.warns(state: .stopped, access: off))
    }

    /// The warning has a line of its own: the phone line stays, and only the receipt of the last handover gives way.
    @Test func notificationsOffKeepsThePhoneLineAndAnyWaitingPoints() {
        func lines(_ handover: String?, waiting: Int = 0, unsaved: Bool = false) -> [String] {
            WatchCaption.lines(
                phone: "Phone with you", handover: handover, unsaved: unsaved, waiting: waiting, notificationsOff: true)
        }
        #expect(lines(nil) == ["Phone with you", "Allow notifications in Settings"])
        #expect(lines("All handed over · 10:42") == ["Phone with you", "Allow notifications in Settings"])
        #expect(lines("3 waiting · last 10:42", waiting: 3) == ["Phone with you", "3 waiting · last 10:42"])
        #expect(lines("Recent points not saved yet", unsaved: true) == ["Recent points not saved yet", "Phone with you"])
    }

    @Test func aRestartedWatchSaysSoBeforeThePhoneLine() {
        let line = WatchCaption.firstLine(status: status(.needsReArm), absent: false, checking: false, lastHeard: now, now: now)
        #expect(line == "Watch restarted. Not tracking.")
    }
}
