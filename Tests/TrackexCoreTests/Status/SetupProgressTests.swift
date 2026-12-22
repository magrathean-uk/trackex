import Foundation
import Testing
@testable import TrackexCore

@MainActor private final class FakeImport {
    var preview = false
    var running = false
    var confirmed = 0
    var confirmDelay: Duration = .zero
    /// What the confirm does when it finishes: take the preview and run, take it and finish, or leave it.
    var effect: Effect = .runs
    enum Effect { case runs, finishesAtOnce, refuses }

    func confirm() async {
        confirmed += 1
        try? await Task.sleep(for: confirmDelay)
        switch effect {
        case .runs: preview = false; running = true
        case .finishesAtOnce: preview = false
        case .refuses: break
        }
    }
}

@Suite @MainActor struct SetupProgressTests {
    private func start(_ fake: FakeImport, makesPreview: Bool, timeout: Duration = .seconds(2)) async -> HealthImportStartOutcome {
        await HealthImportStart.run(
            prepare: { fake.preview = makesPreview }, previewReady: { fake.preview },
            confirm: { await fake.confirm() }, importRunning: { fake.running }, timeout: timeout, poll: .milliseconds(5))
    }

    // MARK: Connection check

    @Test func onlyAPassedCheckHasASuccessHeadingAndGlyph() {
        for phase in [CheckRunPhase.idle, .running, .failed] {
            #expect(ConnectionHeading.symbol(phase) != "checkmark.circle.fill")
            #expect(!ConnectionHeading.title(phase).contains("confirmed"))
        }
        #expect(ConnectionHeading.symbol(.passed) == "checkmark.circle.fill")
        #expect(ConnectionHeading.title(.passed) == "Connection confirmed")
    }

    @Test func aResultReadsBackOnlyForThePairingItWasReachedFor() {
        let device = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let old = PairingIdentity(deviceID: device, hubURL: URL(string: "https://hub.example.test")!, tlsPin: "aa")
        let replaced = PairingIdentity(
            deviceID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, hubURL: old.hubURL, tlsPin: "aa")
        let result = PairingBound(pairing: old, value: CheckRunPhase.passed, at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(result.current(for: old) == result)
        #expect(result.current(for: replaced) == nil)
        #expect(result.current(for: nil) == nil)
    }

    @Test func aRenewedBearerIsTheSamePairingAndAnUnpairedStateHasNone() {
        let device = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let url = URL(string: "https://hub.example.test")!
        let first = HubCredential(hubURL: url, tlsPin: "aa", deviceID: device, expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
        var renewed = first
        renewed.expiresAt = Date(timeIntervalSince1970: 1_950_000_000)
        #expect(PairingIdentity(.paired(first)) == PairingIdentity(.paired(renewed)))
        #expect(PairingIdentity(.unpaired) == nil)
        #expect(PairingIdentity(nil) == nil)
        var repinned = first
        repinned.tlsPin = "bb"
        #expect(PairingIdentity(.paired(first)) != PairingIdentity(.paired(repinned)))
    }

    // MARK: Health start

    @Test func anEmptyPreviewStartsNothingAndDoesNotMoveOn() async {
        let fake = FakeImport()
        let outcome = await start(fake, makesPreview: false)
        #expect(outcome == .noPreview && !outcome.movesOn && fake.confirmed == 0)
    }

    @Test func aRunningImportMovesOn() async {
        let fake = FakeImport()
        fake.confirmDelay = .milliseconds(30)
        let outcome = await start(fake, makesPreview: true)
        #expect(outcome == .started && outcome.movesOn && fake.running)
    }

    @Test func aShortRunThatIsAlreadyOverMovesOn() async {
        let fake = FakeImport()
        fake.effect = .finishesAtOnce
        let outcome = await start(fake, makesPreview: true)
        #expect(outcome == .finishedQuickly && outcome.movesOn)
    }

    @Test func aSlowStartDoesNotMoveOnAndSaysSo() async {
        let fake = FakeImport()
        fake.confirmDelay = .seconds(3)
        let outcome = await start(fake, makesPreview: true, timeout: .milliseconds(100))
        #expect(outcome == .slowStart && !outcome.movesOn)
        #expect(HealthImportStart.note(outcome)?.contains("slow to start") == true)
    }

    @Test func aFailedStartIsRefusedNotStarted() async {
        let fake = FakeImport()
        fake.effect = .refuses
        let outcome = await start(fake, makesPreview: true)
        #expect(outcome == .refused && !outcome.movesOn)
        #expect(HealthImportStart.note(outcome)?.contains("did not start") == true)
    }

    @Test func cancellationIsNotASuccess() async {
        let fake = FakeImport()
        fake.confirmDelay = .seconds(3)
        let task = Task { @MainActor in await start(fake, makesPreview: true, timeout: .seconds(2)) }
        try? await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let outcome = await task.value
        #expect(outcome == .cancelled && !outcome.movesOn)
    }

    @Test func theHealthActionExplainsWhatItStartsAndWhatFollows() {
        #expect(HealthImportStart.explanation.contains("starts importing"))
        #expect(HealthImportStart.explanation.contains("background"))
    }

    // MARK: Outbox

    @Test func unknownRefusedWaitingAndEmptyOutboxesAreDistinct() {
        #expect(OutboxReadiness(nil) == .unknown)
        #expect(OutboxReadiness(OutboxStatus()) == .empty)
        #expect(OutboxReadiness(OutboxStatus(pendingPoints: 3, queuedOperations: 1)) == .waiting(points: 3, operations: 1))
        #expect(OutboxReadiness(OutboxStatus(pendingPoints: 3, queuedOperations: 1, quarantinedOperations: 1, quarantinedPoints: 2))
            == .refused(points: 2, operations: 1))
        let causes = [OutboxReadiness.unknown, .waiting(points: 1, operations: 1), .refused(points: 1, operations: 1)]
            .map { $0.failureCause }
        #expect(Set(causes.compactMap { $0 }).count == 3)
        #expect(OutboxReadiness.empty.failureCause == nil)
    }

    // MARK: Failed step

    @Test func eachFailedStepIsNamedAndOnlyContinuingWorkIsPromised() {
        let all: [SetupStageKind] = [.history, .health, .outbox, .tiles]
        #expect(Set(all.map(SetupFailureText.heading)).count == 4)
        #expect(SetupFailureText.heading(.history) != "Import interrupted")
        #expect(!SetupFailureText.message(.history).contains("background"))
        #expect(!SetupFailureText.message(.tiles).contains("background"))
        #expect(SetupFailureText.message(.outbox).contains("sent when the hub can take them"))
        #expect(SetupFailureText.longWait(.health).contains("background"))
        #expect(SetupFailureText.longWait(.history).contains("map loads history when it opens"))
    }
}
