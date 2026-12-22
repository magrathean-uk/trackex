import Foundation
import Testing
@testable import TrackexCore

@Suite struct TrackingEvidenceTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func anEngineThatHasNotStartedIsNotRecording() {
        let evidence = TrackingEvidence()
        #expect(evidence.live(engineRunning: false) == .notRunning)
        #expect(TrackingLiveText.isPositive(evidence.live(engineRunning: false)) == false)
    }

    @Test func aRunningEngineWithNoFixIsWaitingNotRecording() {
        var evidence = TrackingEvidence()
        evidence.engineStarted(at: t0)
        #expect(evidence.live(engineRunning: true) == .waitingForFix)
        let detail = TrackingLiveText.detail(.waitingForFix, now: t0) ?? ""
        #expect(detail.contains("Nothing is saved"))
    }

    @Test func aUsableFixThatStoredNothingNeverImpliesASavedPoint() {
        var evidence = TrackingEvidence()
        evidence.engineStarted(at: t0)
        evidence.usableFix(at: t0 + 5)
        let live = evidence.live(engineRunning: true)
        #expect(live == .fixReceived(fixAt: t0 + 5))
        #expect(TrackingLiveText.isPositive(live) == false)
        let detail = TrackingLiveText.detail(live, now: t0 + 6) ?? ""
        #expect(detail.contains("Last fix") && detail.contains("No point saved yet"))
        #expect(!detail.contains("Last saved"))
    }

    @Test func aSavedPointSinceTheStartIsRecordingAndLabelledAsSaved() {
        var evidence = TrackingEvidence()
        evidence.engineStarted(at: t0)
        evidence.usableFix(at: t0 + 5)
        evidence.pointSaved(at: t0 + 6)
        let live = evidence.live(engineRunning: true)
        #expect(live == .recording(savedAt: t0 + 6))
        #expect(TrackingLiveText.detail(live, now: t0 + 7)?.hasPrefix("Last saved") == true)
    }

    @Test func aSavedPointFromBeforeARestartDoesNotCountForTheNewRun() {
        var evidence = TrackingEvidence()
        evidence.engineStarted(at: t0)
        evidence.pointSaved(at: t0 + 6)
        evidence.recoveryBegan(at: t0 + 100)
        #expect(evidence.live(engineRunning: true) == .starting)
        evidence.engineStarted(at: t0 + 101)
        #expect(evidence.live(engineRunning: true) == .starting)
        evidence.usableFix(at: t0 + 110)
        #expect(evidence.live(engineRunning: true) == .fixReceived(fixAt: t0 + 110))
        let text = TrackingLiveText.detail(.waitingForFix, lastSaved: t0 + 6, now: t0 + 7) ?? ""
        #expect(text.contains("Last saved"))
    }

    @Test func aStoppedEngineKeepsNoPositiveStateFromOlderEvidence() {
        var evidence = TrackingEvidence()
        evidence.engineStarted(at: t0)
        evidence.pointSaved(at: t0 + 6)
        evidence.engineStopped(at: t0 + 10)
        #expect(evidence.live(engineRunning: false) == .notRunning)
        // Started again later by another path: the old save is not evidence of the new run.
        #expect(evidence.live(engineRunning: true) == .waitingForFix)
    }

    @Test func aRestartThatGetsNoFixStallsWithAnActionableMessage() {
        var evidence = TrackingEvidence()
        evidence.recoveryBegan(at: t0)
        #expect(evidence.live(engineRunning: true) == .starting)
        evidence.recoveryWaitEnded()
        let live = evidence.live(engineRunning: true)
        #expect(live == .restartStalled)
        #expect(TrackingLiveText.detail(live)?.contains("Try Fix again") == true)
    }

    @Test func aFixThatArrivesBeforeTheWaitEndsIsNotAFault() {
        var evidence = TrackingEvidence()
        evidence.recoveryBegan(at: t0)
        evidence.usableFix(at: t0 + 3)
        evidence.recoveryWaitEnded()
        #expect(evidence.live(engineRunning: true) == .fixReceived(fixAt: t0 + 3))
    }

    @Test func aRefusedRestartIsStalledAndAStopClearsIt() {
        var evidence = TrackingEvidence()
        evidence.recoveryRefused(at: t0)
        #expect(evidence.live(engineRunning: false) == .restartStalled)
        evidence.engineStopped(at: t0 + 1)
        #expect(evidence.live(engineRunning: false) == .notRunning)
    }

    @Test func noMovementAloneIsNeverAFaultWithoutARestart() {
        var evidence = TrackingEvidence()
        evidence.engineStarted(at: t0)
        evidence.usableFix(at: t0 + 5)
        // Hours later with no new fix: still the last fix, never stalled.
        #expect(evidence.live(engineRunning: true) == .fixReceived(fixAt: t0 + 5))
        evidence.recoveryWaitEnded()
        #expect(evidence.live(engineRunning: true) == .fixReceived(fixAt: t0 + 5))
    }
}
