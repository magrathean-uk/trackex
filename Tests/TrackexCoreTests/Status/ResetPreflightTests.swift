import Foundation
import Testing
@testable import TrackexCore

@Suite struct ResetPreflightTests {
    @Test func knownZeroGivesNoPointWarning() {
        let message = ResetPreflight(phone: .confirmed(0), watch: .confirmed(0)).message
        #expect(!message.contains("waiting to reach your hub"))
        #expect(!message.contains("could not be read"))
    }

    @Test func oneAndManyPointsAreCountedOnce() {
        #expect(ResetPreflight(phone: .confirmed(1)).message.contains("1 point is still waiting"))
        let many = ResetPreflight(phone: .confirmed(40), watch: .confirmed(2))
        #expect(many.confirmedPoints == 42)
        #expect(many.message.contains("42 points are still waiting"))
    }

    @Test func refusedPointsAreNamedWithoutBeingCountedAgain() {
        let preflight = ResetPreflight(phone: .confirmed(5), refused: 3)
        #expect(preflight.confirmedPoints == 5)
        #expect(preflight.message.contains("5 points are still waiting") && preflight.message.contains("refused 3"))
    }

    @Test func anUnreadablePhoneQueueNeverLooksLikeZero() {
        let preflight = ResetPreflight(phone: .unavailable)
        #expect(preflight.isUncertain && preflight.confirmedPoints == 0)
        let message = preflight.message
        #expect(message.contains("queue could not be read") && message.contains("may be waiting"))
        #expect(!message.contains("is still waiting to reach"))
    }

    @Test func aLastKnownPhoneCountIsLabelledAndNotConfirmed() {
        let preflight = ResetPreflight(phone: .lastKnown(7))
        #expect(preflight.confirmedPoints == 0 && preflight.isUncertain)
        #expect(preflight.message.contains("last had 7 points"))
    }

    @Test func anOutdatedOrUnavailableWatchReportIsUncertainAndAPhoneWithoutAWatchIsNot() {
        #expect(ResetPreflight(phone: .confirmed(0), watch: nil).isUncertain == false)
        #expect(!ResetPreflight(phone: .confirmed(0), watch: nil).message.contains("Apple Watch's"))
        let outdated = ResetPreflight(phone: .confirmed(2), watch: .lastKnown(4))
        #expect(outdated.confirmedPoints == 2 && outdated.isUncertain)
        #expect(outdated.message.contains("out of date") && outdated.message.contains("last had 4 points"))
        let missing = ResetPreflight(phone: .confirmed(0), watch: .unavailable)
        #expect(missing.message.contains("waiting points are not known"))
    }

    @Test func theWatchCountFollowsTheReportAndThePhoneReceipt() {
        #expect(ResetPreflight.watchCount(report: nil, acknowledged: 3) == nil)
        #expect(ResetPreflight.watchCount(report: (points: 4, floor: 2), acknowledged: 2) == .confirmed(4))
        // The phone saved past the Watch's floor: those points are in its own queue, so no double counting.
        #expect(ResetPreflight.watchCount(report: (points: 4, floor: 2), acknowledged: 5) == .lastKnown(4))
        #expect(ResetPreflight.watchCount(report: (points: nil, floor: 2), acknowledged: 2) == .unavailable)
        #expect(ResetPreflight.watchCount(report: (points: 4, floor: nil), acknowledged: 2) == .unavailable)
        #expect(ResetPreflight.watchCount(report: (points: 4, floor: 2), acknowledged: nil) == .unavailable)
    }

    @Test func theWordsNameTrackexDataOnTheWatchAndNeverImplyADeviceWipeOrHubDeletion() {
        for text in [ResetPreflight.summary, ResetPreflight.watchQueuedNotice] {
            #expect(text.contains("Trackex data"))
            #expect(text.contains("does not erase the watch itself"))
            #expect(text.contains("history on the hub is kept"))
        }
        #expect(!ResetPreflight.summary.contains("Apple Watch will be erased"))
        #expect(ResetPreflight.watchQueuedNotice.contains("next time it connects"))
        #expect(ResetPreflight.summary.contains("now if it is connected"))
    }

    @Test func resetNamesItsBroaderScopeAndSampleModePointsToConnect() {
        #expect(ResetPreflight.settingsScope.contains("Apple Watch") && ResetPreflight.settingsScope.contains("hub is kept"))
        #expect(ResetPreflight.sampleScope.contains("not only the sample data"))
        #expect(ResetPreflight.sampleScope.contains("Connect your own hub"))
    }
}
