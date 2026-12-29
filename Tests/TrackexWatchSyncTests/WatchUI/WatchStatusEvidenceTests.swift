import Foundation
import Testing
import TrackexWatchSync

/// B5c (#293, #294): the status the phone, the wrist and the complication show matches what is known. Synthetic
/// data only; the apps' own linked sources.
@Suite struct WatchStatusEvidenceTests {
    private let now = Date(timeIntervalSince1970: 1_781_604_000)
    private let threshold = WatchPhoneStatus.staleAfter

    // MARK: Phone row and detail share one freshness rule (#293)

    private func report(_ state: WatchState, heard: Date?) -> WatchPhoneStatus {
        WatchPhoneStatus(state: state, lastReport: now, lastHeard: heard, lastSeq: 1, ackedSeq: 1)
    }

    @Test func rowAndDetailAgreeAcrossTheThreshold() {
        for state in [WatchState.full, .zoneSleep] {
            let status = report(state, heard: now)
            for offset in [threshold - 1, threshold, threshold + 1] {
                let at = now.addingTimeInterval(offset)
                #expect(status.rowText(now: at) == status.stateText(now: at))
                #expect(status.isStale(now: at) == (offset > threshold))
                #expect((status.staleLine(now: at) != nil) == status.isStale(now: at))
            }
            #expect(status.rowText(now: now.addingTimeInterval(threshold + 1)).hasSuffix("last known"))
            #expect(status.staleAt == now.addingTimeInterval(threshold))
        }
    }

    @Test func aReportWithNoDateIsQualifiedInBothViews() {
        let undated = report(.full, heard: nil)
        #expect(undated.rowText(now: now) == "Tracking, last known")
        #expect(undated.stateText(now: now) == "Tracking, last known")
        #expect(undated.staleLine(now: now) == WatchPhoneStatus.unheardLine)
    }

    @Test func aQuietArmedStoppedOrIdleWatchGetsNoWarning() {
        let long = now.addingTimeInterval(threshold * 4)
        for state in [WatchState.dormant, .stopped, .idle] {
            let status = report(state, heard: nil)
            #expect(status.rowText(now: long) == status.stateWord)
            #expect(status.staleLine(now: long) == nil && status.staleAt == nil)
        }
    }

    // MARK: A row left on screen (#73)

    /// A clock the test moves: a wait ends at once and takes the time it asked for, or `drift` as well.
    @MainActor private final class Clock {
        var now: Date
        var drift: [TimeInterval] = []
        var waits: [TimeInterval] = []

        init(_ now: Date) { self.now = now }

        func wait(_ seconds: TimeInterval) {
            waits.append(seconds)
            now += seconds + (drift.isEmpty ? 0 : drift.removeFirst())
        }
    }

    @MainActor private func shown(_ status: WatchPhoneStatus, _ clock: Clock) async -> [String] {
        var texts: [String] = []
        await status.follow(now: { clock.now }, wait: { clock.wait($0) }, show: { texts.append(status.rowText(now: $0)) })
        return texts
    }

    /// Heard just under twelve hours ago, then nothing: no new report, no notification and no change of scene.
    @Test @MainActor func aRowLeftOnScreenTurnsIntoLastKnownByItself() async {
        for (state, word) in [(WatchState.full, "Tracking"), (.zoneSleep, "In a zone")] {
            let status = report(state, heard: now.addingTimeInterval(60 - threshold))
            let clock = Clock(now)
            #expect(await shown(status, clock) == [word, "\(word), last known"])
            #expect(clock.waits == [61], "one wait, to just after the threshold")
            #expect(status.rowText(now: clock.now) == status.stateText(now: clock.now), "the page says the same")
        }
    }

    @Test @MainActor func atTheThresholdTheStateIsStillCurrent() async {
        let clock = Clock(now)
        let status = report(.full, heard: now.addingTimeInterval(-threshold))
        #expect(await shown(status, clock) == ["Tracking", "Tracking, last known"])
        #expect(clock.waits == [1])
    }

    @Test @MainActor func aRowWithNothingToWaitForNeverWaits() async {
        let clock = Clock(now)
        #expect(await shown(report(.full, heard: nil), clock) == ["Tracking, last known"])
        #expect(await shown(report(.zoneSleep, heard: now.addingTimeInterval(-threshold - 1)), clock) == ["In a zone, last known"])
        for state in [WatchState.dormant, .stopped, .idle, .needsReArm] {
            let status = report(state, heard: now)
            #expect(await shown(status, clock) == [status.stateWord])
        }
        #expect(clock.waits.isEmpty)
    }

    @Test @MainActor func aClockSetBackMeanwhileIsWaitedOutAgain() async {
        let clock = Clock(now)
        clock.drift = [-600]
        let status = report(.full, heard: now.addingTimeInterval(60 - threshold))
        #expect(await shown(status, clock) == ["Tracking", "Tracking", "Tracking, last known"])
        #expect(clock.waits == [61, 600])
    }

    /// The app comes back with the clock set back past the limit: the row starts again, and waits for it once more.
    @Test @MainActor func startedAgainARowForgetsThatTheReportWasOld() async {
        let clock = Clock(now)
        let status = report(.full, heard: now.addingTimeInterval(-threshold - 3_600))
        #expect(await shown(status, clock) == ["Tracking, last known"])
        clock.now -= 7_200
        #expect(await shown(status, clock) == ["Tracking", "Tracking, last known"])
        #expect(clock.waits == [3_601])
    }

    /// A report already last known when it was followed, then a clock set back: followed again (the row does that on
    /// foreground and on a clock change) it is current, and turns last known at its own expiry.
    @Test @MainActor func followedAgainAfterTheClockWentBackItWaitsForTheRightExpiry() async {
        let status = report(.full, heard: now.addingTimeInterval(-threshold - 60))
        let clock = Clock(now)
        #expect(await shown(status, clock) == ["Tracking, last known"])
        #expect(clock.waits.isEmpty)
        clock.now = now.addingTimeInterval(-600)
        #expect(await shown(status, clock) == ["Tracking", "Tracking, last known"])
        #expect(clock.waits == [541])
    }

    /// Leaving Settings or a newer report cancels the wait; the old report must not speak again.
    @Test @MainActor func aCancelledRowSaysNothingMore() async {
        let status = report(.full, heard: now.addingTimeInterval(60 - threshold))
        var times = 0
        let row = Task { @MainActor in
            await status.follow(now: { now }, wait: { _ in try await Task.sleep(for: .seconds(3_600)) }, show: { _ in times += 1 })
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while times == 0, ContinuousClock.now < deadline { await Task.yield() }
        row.cancel()
        await row.value
        #expect(times == 1)
    }

    // MARK: Handover on the wrist (#293)

    @Test func coldStartRestoreAndPolicyOnlyContextsNeverCreateAHandoverTime() {
        var ledger = HandoverLedger()
        // A restored queue, a context with an unchanged acknowledgement and a reset delete nothing.
        let moved1 = ledger.confirm(deleted: 0, at: now)
        #expect(!moved1)
        #expect(ledger.last == nil)
        var restored = HandoverLedger(last: now)
        let moved2 = restored.confirm(deleted: 0, at: now.addingTimeInterval(60))
        #expect(!moved2)
        #expect(restored.last == now, "a persisted time is kept, not renewed")
        restored.reset()
        #expect(restored.last == nil)
    }

    @Test func aConfirmedReceiptAdvancesTheTimeOnce() {
        var ledger = HandoverLedger()
        let moved3 = ledger.confirm(deleted: 2, at: now)
        #expect(moved3)
        #expect(ledger.last == now)
        // The same acknowledgement again deletes nothing.
        let moved4 = ledger.confirm(deleted: 0, at: now.addingTimeInterval(30))
        #expect(!moved4)
        #expect(ledger.last == now)
        let moved5 = ledger.confirm(deleted: 1, at: now.addingTimeInterval(60))
        #expect(moved5)
        #expect(ledger.last == now.addingTimeInterval(60))
        // A clock that went back never moves it back.
        let moved6 = ledger.confirm(deleted: 1, at: now)
        #expect(!moved6)
    }

    @Test func aSaveFailureLeadsTheCaptionAndNothingClaimsAHandover() {
        let handover = WatchCaption.handover(waiting: 0, unsaved: true, last: now, now: now)
        #expect(handover == "Recent points not saved yet")
        #expect(WatchCaption.lines(phone: "Phone with you", handover: handover, unsaved: true)
                == ["Recent points not saved yet", "Phone with you"])
        let receipt = WatchCaption.handover(waiting: 0, last: now, now: now)
        #expect(WatchCaption.lines(phone: "Phone with you", handover: receipt, unsaved: false)
                == ["Phone with you", receipt ?? ""])
        #expect(WatchCaption.lines(phone: "Phone with you", handover: nil, unsaved: false) == ["Phone with you"])
    }

    /// Until the queue has been read the count is unknown: nothing is said to be handed over, and nothing to wait.
    @Test func anUnreadQueueClaimsNothing() {
        let now = Date(timeIntervalSince1970: 1_781_604_000)
        #expect(WatchCaption.handover(waiting: nil, last: now, now: now) == nil)
        #expect(WatchCaption.handover(waiting: nil, last: nil, now: now) == nil)
        #expect(WatchCaption.handover(waiting: nil, unsaved: true, last: now, now: now) == "Recent points not saved yet")
        #expect(WatchCaption.lines(phone: "Phone with you", handover: nil, unsaved: false, waiting: nil) == ["Phone with you"])
        #expect(WatchCaption.lines(phone: "Phone with you", handover: nil, unsaved: false, waiting: nil, notificationsOff: true)
            == ["Phone with you", WatchCaption.allowNotifications])
        #expect(WatchCaption.handover(waiting: 0, last: now, now: now)?.hasPrefix("All handed over") == true)
    }

    // MARK: Complication faces (#294)

    private func face(_ state: String?, blocked: String? = nil, waiting: Int = 0) -> ComplicationState {
        ComplicationState.read(state: state, blocked: blocked, waiting: waiting, currentBoot: 1_000)
    }

    @Test func aMissingOrUnknownSnapshotIsNotTrackingOff() {
        #expect(face(nil) == .unavailable && face("garbled") == .unavailable)
        #expect(face(nil).text == "Status unknown" && face(nil).cornerText == "Unknown")
        #expect(face(nil).glyph == "questionmark.circle" && face(nil).hint == "Open Trackex to check")
        #expect(face("idle").text == "Tracking off" && face("idle").cornerText == "Off")
        #expect(face("idle").glyph == "location.slash" && !face("idle").isUnavailable)
    }

    @Test func everyFamilyCarriesTheStateWordsTheWatchScreenUses() {
        let cases: [(String, WatchState)] = [
            ("idle", .idle), ("dormant", .dormant), ("full", .full), ("zone-sleep", .zoneSleep),
            ("stopped", .stopped), ("needs-re-arm", .needsReArm)
        ]
        for (raw, state) in cases {
            let screen = WatchStatus(state: state)
            let shown = face(raw)
            // The widget's own mapping: the screen's word, except Re-arm, which the complication has no button to say.
            #expect(shown.text == (state == .needsReArm ? "Re-arm" : screen.label), "\(raw)")
            #expect(shown.glyph == screen.glyph, "\(raw)")
            #expect(shown.cornerText.count <= 12)
        }
        #expect(face("zone-sleep").cornerText == "Zone")
        let blocked = face("dormant", blocked: "location-off")
        #expect(blocked.text == WatchStatus(state: .dormant, blocked: .locationOff).label)
        #expect(blocked.cornerText == "Location off" && face("full", blocked: "while-using").cornerText == "Limited")
        #expect(face("dormant", blocked: "location-undecided").cornerText == "Not set")
        #expect(blocked.glyph == "location.slash" && blocked.hint == "Allow location in Settings")
        // A blocked cause stored under a state that promises nothing is not shown.
        #expect(face("stopped", blocked: "location-off").text == "Stopped")
    }

    @Test func aRestartShowsReArmNotTheMirroredState() {
        let restarted = ComplicationState.read(
            state: "full", waiting: 3, storedBoot: 1_000, currentBoot: 5_000)
        #expect(restarted.state == "needs-re-arm" && restarted.cornerText == "Re-arm")
        #expect(restarted.hint == "Tap to restore tracking")
    }

    @Test func waitingIsAnIndicatorNeverATotalInEveryFamily() {
        for count in [1, 2, 4_000] {
            let shown = face("full", waiting: count)
            #expect(shown.cornerText == "Tracking", "the corner keeps the state, not a count")
            #expect(shown.hint == "Points waiting")
            #expect(![shown.text, shown.cornerText, shown.hint ?? ""].contains { $0.contains(String(count)) })
        }
        #expect(face("full", waiting: 0).hint == nil)
    }

    @Test func aTimelineReloadHappensOnlyAtTheEdgesNotPerPoint() {
        func reload(_ old: Int, _ new: Int) -> Bool {
            ComplicationReload.needed(
                old: .init(state: "full", blocked: nil, waiting: old), new: .init(state: "full", blocked: nil, waiting: new))
        }
        #expect(reload(0, 1) && reload(5, 0))
        #expect(!reload(1, 2) && !reload(2, 40) && !reload(40, 3) && !reload(0, 0))
        #expect(ComplicationReload.needed(
            old: .init(state: "full", blocked: nil, waiting: 2), new: .init(state: "stopped", blocked: nil, waiting: 2)))
        #expect(ComplicationReload.needed(
            old: .init(state: nil, blocked: nil, waiting: 0), new: .init(state: "idle", blocked: nil, waiting: 0)))
    }

    // MARK: One-press actions bound to the shown state (#294)

    @Test func theLinkNamesTheShownState() {
        for raw in ["idle", "full", "needs-re-arm", "unavailable"] {
            let url = face(raw == "unavailable" ? nil : raw).link
            #expect(url.flatMap(ComplicationPress.shownState(in:)) == raw)
            #expect(url?.scheme == ComplicationPress.scheme && url?.host() == ComplicationPress.host)
        }
        #expect(face("dormant", blocked: "location-off").link.map(ComplicationPress.blockedShown(in:)) == true)
        #expect(face("dormant").link.map(ComplicationPress.blockedShown(in:)) == false)
    }

    @Test func anOldFaceTappedAfterStopOpensStatusWithoutArming() {
        for shown in ["full", "zone-sleep", "dormant", "unavailable", nil] {
            #expect(ComplicationPress.action(shown: shown, current: "stopped") == .openStatus)
            #expect(ComplicationPress.action(shown: shown, current: "idle") == .openStatus)
        }
        // The face said re-arm, but the owner has since stopped the watch.
        #expect(ComplicationPress.action(shown: "needs-re-arm", current: "stopped") == .openStatus)
    }

    @Test func aCurrentEligibleFaceStillWorksInOnePress() {
        #expect(ComplicationPress.action(shown: "idle", current: "idle") == .press)
        #expect(ComplicationPress.action(shown: "stopped", current: "stopped") == .press)
        #expect(ComplicationPress.action(shown: "idle", current: "stopped") == .press, "both are armable")
        #expect(ComplicationPress.action(shown: "needs-re-arm", current: "needs-re-arm") == .press)
    }

    @Test func aBlockedOrAlreadyActiveSessionIsLeftAlone() {
        for current in ["full", "zone-sleep", "dormant"] {
            #expect(ComplicationPress.action(shown: "idle", current: current) == .openStatus)
            #expect(ComplicationPress.action(shown: "stopped", current: current) == .openStatus)
            #expect(ComplicationPress.action(shown: "needs-re-arm", current: current) == .openStatus)
            #expect(ComplicationPress.action(shown: current, current: current) == .openStatus)
        }
        #expect(ComplicationPress.action(shown: "dormant", blockedShown: true, current: "dormant") == .openStatus)
    }
}
