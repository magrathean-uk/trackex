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
        #expect(status(.idle).controlAccessibilityLabel == "Arm tracking")
        #expect(status(.idle, .b).controlAccessibilityLabel == "Start tracking")
        #expect(status(.needsReArm).controlAccessibilityLabel == "Re-arm tracking")
    }

    // MARK: Phone line

    private func phone(
        _ status: WatchStatus, absent: Bool, checking: Bool = false, lastHeard: Date? = nil
    ) -> String {
        WatchCaption.phone(status: status, absent: absent, checking: checking, lastHeard: lastHeard, now: now)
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
    }

    @Test func theToleranceMatchesTheAppsBootRecord() {
        #expect(ComplicationRestart.toleranceSeconds == BootRecord.toleranceSeconds)
    }

    // MARK: Phone Watch screen

    private func received(_ state: WatchState, lastSeq: Int) -> ReceivedWatchContext {
        ReceivedWatchContext(installID: UUID(), state: state, lastSeq: lastSeq, receivedAt: now)
    }

    @Test func thePhoneScreenSaysTheStateAndHowManyBatchesWait() {
        let armed = WatchPhoneStatus(received(.dormant, lastSeq: 9), ackedSeq: 6)
        #expect(armed.stateWord == "Armed" && armed.batchesWaiting == 3 && armed.batchesText == "3 batches")
        #expect(!armed.needsReArm)
        #expect(WatchPhoneStatus(received(.full, lastSeq: 4), ackedSeq: 3).batchesText == "1 batch")
        #expect(WatchPhoneStatus(received(.stopped, lastSeq: 4), ackedSeq: 4).batchesText == "None")
        // An acknowledgement ahead of the last sequence (a reinstalled watch) never shows a negative count.
        #expect(WatchPhoneStatus(received(.idle, lastSeq: 0), ackedSeq: 12).batchesWaiting == 0)
    }

    @Test func thePhoneScreenFlagsARestartedWatch() {
        let restarted = WatchPhoneStatus(received(.needsReArm, lastSeq: 2), ackedSeq: 2)
        #expect(restarted.needsReArm && restarted.stateWord == "Needs re-arming")
        #expect(restarted.glyph == "exclamationmark.circle.fill")
    }
}
