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
        let waitingAndHeld = OutboxStatus(
            pendingPoints: 5, queuedOperations: 1, quarantinedOperations: 1, quarantinedPoints: 2,
            quarantineReasons: [OutboxStatus.deletedAreaCode], deletedAreaPoints: 2)
        #expect(OutboxReadiness(waitingAndHeld) == .waiting(points: 3, operations: 1))
        let causes = [OutboxReadiness.unknown, .waiting(points: 1, operations: 1), .refused(points: 1, operations: 1)]
            .map { $0.failureCause }
        #expect(Set(causes.compactMap { $0 }).count == 3)
        #expect(OutboxReadiness.empty.failureCause == nil)
    }

    @Test func locallyHeldPointsAreNotCountedAsRefused() {
        // Two refused, three of a deleted area and four the hub could not prove it may take.
        let mixed = OutboxStatus(
            pendingPoints: 9, quarantinedOperations: 3, quarantinedPoints: 9,
            quarantineReasons: ["invalid_body", OutboxStatus.deletedAreaCode, OutboxStatus.unprovedInputCode],
            deletedAreaPoints: 3, unprovedPoints: 4)
        #expect(OutboxReadiness(mixed) == .refused(points: 2, operations: 3))
        #expect(OutboxReadiness(mixed).failureCause == "The hub refused 2 points")
    }

    @Test func purelyLocalHoldsReportNoRefusal() {
        for reason in [OutboxStatus.deletedAreaCode, OutboxStatus.unprovedInputCode] {
            let held = OutboxStatus(
                pendingPoints: 3, quarantinedOperations: 1, quarantinedPoints: 3, quarantineReasons: [reason],
                deletedAreaPoints: reason == OutboxStatus.deletedAreaCode ? 3 : 0,
                unprovedPoints: reason == OutboxStatus.unprovedInputCode ? 3 : 0)
            #expect(!held.hasHubRefusal)
            #expect(OutboxReadiness(held) == .held(points: 3, operations: 1))
            #expect(OutboxReadiness(held).failureCause == "This iPhone is holding back 3 points")
        }
        let changed = OutboxStatus(quarantinedOperations: 1, quarantineReasons: ["history_recovery_changed"])
        #expect(OutboxReadiness(changed).failureCause == "This iPhone is holding back an upload")
        let changedUndo = OutboxStatus(
            quarantinedOperations: 1, quarantineReasons: ["history_recovery_changed"], quarantinedUndos: 1)
        #expect(!changedUndo.hasHubRefusal)
        let refusedDelete = OutboxStatus(quarantinedOperations: 1, quarantineReasons: ["invalid_request"])
        #expect(OutboxReadiness(refusedDelete) == .refused(points: 0, operations: 1))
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
