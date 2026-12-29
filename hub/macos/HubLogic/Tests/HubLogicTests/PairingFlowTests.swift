import Foundation
import Testing
@testable import HubLogic

/// #314: a result belongs to the code on screen or to nothing. Synthetic invitations only.
@Suite struct PairingFlowTests {
    private let now = Date(timeIntervalSince1970: 1_781_604_000)

    private func showing(_ expires: TimeInterval = 900) -> (PairingFlow, Int) {
        var flow = PairingFlow()
        let generation = flow.beginCode()
        let r1 = flow.codeCreated(generation: generation, expiresAt: now.addingTimeInterval(expires))
        #expect(r1)
        return (flow, generation)
    }

    /// Ticks to the next poll and starts it.
    private func startPoll(_ flow: inout PairingFlow, from start: Date) -> Int? {
        var second = 0
        while second < 6 {
            second += 1
            _ = flow.tick(now: start.addingTimeInterval(TimeInterval(second)))
            if let generation = flow.pollIfDue() { return generation }
        }
        return nil
    }

    @Test func aSeparatePairingMissingOrUnchangedCountCannotConfirmThisCode() {
        var (flow, _) = showing()
        var poll = startPoll(&flow, from: now)
        // The first answer is the baseline, not a rise.
        let r2 = poll.map { flow.pollFinished(generation: $0, devices: 2) }
        #expect(r2 == false)
        #expect(flow.baseline == 2)
        // Missing count, unchanged count and a fall say nothing.
        for devices in [nil, 2, 1] as [Int?] {
            poll = startPoll(&flow, from: now.addingTimeInterval(10))
            let r3 = poll.map { flow.pollFinished(generation: $0, devices: devices) }
            #expect(r3 == false)
        }
        #expect(!flow.countRose)
        #expect(flow.baseline == 1, "a fall lowers the baseline so a later rise still counts")
    }

    @Test func aRiseGivesNeutralGuidanceOnceAndKeepsTheCode() {
        var (flow, _) = showing()
        var poll = startPoll(&flow, from: now)
        _ = poll.map { flow.pollFinished(generation: $0, devices: 1) }
        poll = startPoll(&flow, from: now.addingTimeInterval(10))
        let r4 = poll.map { flow.pollFinished(generation: $0, devices: 2) }
        #expect(r4 == true)
        #expect(flow.countRose && flow.isShowing, "the code stays: the count cannot say it was this code")
        poll = startPoll(&flow, from: now.addingTimeInterval(20))
        let r5 = poll.map { flow.pollFinished(generation: $0, devices: 3) }
        #expect(r5 == false, "said once")
        #expect(!PairingFlow.countRoseNote.contains("Phone paired"))
        #expect(
            PairingFlow.countRoseNote
                == "A device was added to the hub. If your phone says it is paired, choose Done.")
    }

    @Test func aSlowPollForAnOldCodeNeverTouchesTheReplacement() {
        var (flow, _) = showing()
        let old = startPoll(&flow, from: now)
        #expect(old != nil)
        // New Code while that poll is still out.
        let next = flow.beginCode()
        let r6 = flow.codeCreated(generation: next, expiresAt: now.addingTimeInterval(900))
        #expect(r6)
        let r7 = old.map { flow.pollFinished(generation: $0, devices: 99) }
        #expect(r7 == false)
        #expect(flow.baseline == nil && !flow.countRose && flow.isShowing)
        // The old creation result is dropped as well.
        let stale = flow.beginCode()
        let fresh = flow.beginCode()
        let r8 = flow.codeCreated(generation: stale, expiresAt: now.addingTimeInterval(1))
        #expect(!r8)
        let r9 = flow.codeFailed(generation: fresh, message: "No hub.")
        #expect(r9)
        let r10 = flow.codeFailed(generation: stale, message: "Old.")
        #expect(!r10)
        #expect(flow.phase == .failed("No hub."))
    }

    @Test func oneOutstandingPollAndNoneAfterExpiryOrClose() {
        var (flow, _) = showing(10)
        var due: Int?
        for second in 1...3 {
            _ = flow.tick(now: now.addingTimeInterval(TimeInterval(second)))
            due = flow.pollIfDue()
        }
        #expect(due != nil)
        // The poll is slow: the next intervals start nothing.
        for second in 4...9 {
            _ = flow.tick(now: now.addingTimeInterval(TimeInterval(second)))
            let r11 = flow.pollIfDue()
            #expect(r11 == nil)
        }
        let r12 = flow.tick(now: now.addingTimeInterval(10))
        #expect(r12 == .expired)
        #expect(flow.phase == .expired)
        let r13 = due.map { flow.pollFinished(generation: $0, devices: 5) }
        #expect(r13 == false, "it lands after expiry")
        let r14 = flow.pollIfDue()
        #expect(r14 == nil)

        var (closing, _) = showing()
        let poll = startPoll(&closing, from: now)
        closing.close()
        let r15 = poll.map { closing.pollFinished(generation: $0, devices: 5) }
        #expect(r15 == false)
        #expect(closing.phase == .idle)
        let afterClose = closing.tick(now: now)
        let dueAfterClose = closing.pollIfDue()
        #expect(afterClose == .nothing && dueAfterClose == nil)
    }

    @Test func closeAndReopenStartsFromNothing() {
        var (flow, _) = showing()
        let poll = startPoll(&flow, from: now)
        _ = poll.map { flow.pollFinished(generation: $0, devices: 4) }
        flow.close()
        let reopened = flow.beginCode()
        #expect(flow.baseline == nil && !flow.countRose && !flow.pollInFlight)
        let r17 = flow.codeCreated(generation: reopened, expiresAt: now.addingTimeInterval(60))
        #expect(r17)
        let r18 = flow.tick(now: now.addingTimeInterval(1))
        #expect(r18 == .countdown(seconds: 59))
    }

    @Test func onlyACodeThatCouldStillPairAPhoneNeedsCancelling() {
        var flow = PairingFlow()
        #expect(!flow.holdsCode)
        let generation = flow.beginCode()
        #expect(flow.holdsCode, "the hub may have made it before the window hears of it")
        let shown = flow.codeCreated(generation: generation, expiresAt: now.addingTimeInterval(1))
        #expect(shown && flow.holdsCode)
        _ = flow.tick(now: now.addingTimeInterval(2))
        #expect(!flow.holdsCode, "it has expired")
        let failing = flow.beginCode()
        let failed = flow.codeFailed(generation: failing, message: "No hub.")
        #expect(failed && !flow.holdsCode)
    }

    @Test func theFingerprintIsWholeAndGroupedAsOnThePhone() {
        let pin = "9f2c41d0" + String(repeating: "ab", count: 28)
        let rows = PairingFlow.fingerprint(pin).split(separator: "\n")
        #expect(rows.count == 2 && rows.allSatisfy { $0.split(separator: " ").count == 16 })
        #expect(rows.first?.hasPrefix("9F 2C 41 D0 AB") == true)
        #expect(rows.joined().filter { $0 != " " }.lowercased() == pin)
    }

    @Test func theCountdownReadsAsMinutesAndSeconds() {
        #expect(PairingFlow.countdownText(seconds: 900) == "Single use. Expires in 15:00")
        #expect(PairingFlow.countdownText(seconds: 61) == "Single use. Expires in 1:01")
    }
}
