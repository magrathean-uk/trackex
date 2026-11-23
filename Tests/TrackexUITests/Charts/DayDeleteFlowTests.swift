import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// R1-ALERTS round 2: the delete-this-day action always deletes (and queues the hub delete) or shows why
/// not, and every step leaves a log line.
@MainActor
@Suite("Day delete flow")
struct DayDeleteFlowTests {
    private let day = LocalDay("2026-11-13")!

    @Test("The dialog's Delete always deletes or says why not, and every step is logged")
    func confirmAlwaysActs() async {
        let log = DayDeleteLog()
        let history = ChartsHistory(points: ChartsFixture.steady)
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        let model = DayModel(day: day, history: history, deletions: deletions, diagnostics: log)
        await model.load()
        model.askToDelete()
        model.cancelDelete()
        #expect(model.deletion == .idle)
        // The question state was lost before the tap (the old silent no-op): the tap still deletes.
        let task = model.confirmDelete()
        #expect(model.deletion == .running, "the state leaves the question inside the tap")
        await task?.value
        #expect(await deletions.targets == [.day(day)])
        #expect(model.dayIsGone)
        #expect(model.deletion == .pending)
        // A second tap while the deletion is pending does not delete again, and says so in the log.
        #expect(model.confirmDelete() == nil)
        model.askToDelete()
        #expect(await deletions.targets == [.day(day)])
        #expect(log.events == [
            "day_delete_asked", "day_delete_cancelled state=confirming", "day_delete_confirmed state=idle",
            "day_delete_done local_deleted=11", "day_delete_ignored state=pending step=confirm",
            "day_delete_ignored state=pending step=ask"
        ])
    }

    @Test("A failed local delete is logged with its error")
    func failureIsLogged() async {
        let log = DayDeleteLog()
        let deletions = ChartsDeletions(script: [])
        await deletions.setFailDelete(true)
        let model = DayModel(day: day, history: ChartsHistory(points: ChartsFixture.steady), deletions: deletions, diagnostics: log)
        await model.load()
        model.askToDelete()
        await model.confirmDelete()?.value
        #expect(log.events.last?.hasPrefix("day_delete_failed error_code=") == true)
        #expect(model.deletionBanner?.hasPrefix("The day could not be deleted") == true)
    }
}

/// R1-ALERTS round 3: a day already pending deletion, or scrubbed, offers no second delete from any
/// path that opens it; a day that cannot be read can still be deleted.
@MainActor
@Suite("Day delete once")
struct DayDeleteOnceTests {
    private let day = LocalDay("2026-11-13")!

    @Test("A day reopened while its deletion is pending shows as pending and cannot be deleted again")
    func pendingDayIsNotDeletedTwice() async {
        let log = DayDeleteLog()
        // The cache was scrubbed by the first delete; the reopened screen (map, period pill's Open day,
        // a day arrow) reads an empty day.
        let history = ChartsHistory(points: [])
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        await deletions.setPending([DeletionTicket(id: DeletionID(rawValue: 7), target: .day(day), localDeleted: 11)])
        let model = DayModel(day: day, history: history, deletions: deletions, diagnostics: log)
        await model.load()
        #expect(model.deletion == .pending)
        #expect(model.dayIsGone)
        #expect(!model.canDelete)
        model.askToDelete()
        #expect(model.confirmDelete() == nil)
        #expect(await deletions.targets.isEmpty)
        #expect(log.events == [
            "day_delete_already_pending", "day_delete_ignored state=pending step=ask",
            "day_delete_ignored state=pending step=confirm"
        ])
    }

    @Test("Another day's pending deletion does not block this one")
    func otherDayPendingDoesNotBlock() async {
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        let other = LocalDay("2026-11-12")!
        await deletions.setPending([DeletionTicket(id: DeletionID(rawValue: 7), target: .day(other), localDeleted: 3)])
        let model = DayModel(day: day, history: ChartsHistory(points: ChartsFixture.steady), deletions: deletions)
        await model.load()
        #expect(model.canDelete)
        await model.confirmDelete()?.value
        #expect(await deletions.targets == [.day(day)])
    }

    @Test("A scrubbed day with no points offers no delete")
    func scrubbedDayOffersNoDelete() async {
        let log = DayDeleteLog()
        let deletions = ChartsDeletions(script: [])
        let model = DayModel(day: day, history: ChartsHistory(points: []), deletions: deletions, diagnostics: log)
        await model.load()
        #expect(!model.canDelete)
        #expect(model.confirmDelete() == nil)
        #expect(await deletions.targets.isEmpty)
        #expect(log.events == ["day_delete_ignored state=empty step=confirm"])
    }

    @Test("A day that cannot be read offline can still be deleted by its date")
    func unreadableDayCanBeDeleted() async {
        let history = ChartsHistory(points: ChartsFixture.steady)
        await history.setFailing(true)
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        let model = DayModel(day: day, history: history, deletions: deletions)
        await model.load()
        guard case .failed = model.phase else {
            Issue.record("expected the read to fail")
            return
        }
        #expect(model.canDelete)
        model.askToDelete()
        await model.confirmDelete()?.value
        #expect(await deletions.targets == [.day(day)])
        #expect(model.dayIsGone && model.phase == .ready && model.deletion == .pending)
    }

    @Test("Points recorded on a day after its deletion stay visible and deletable while the deletion is pending")
    func newPointsOnAPendingDayAreShown() async {
        // The read hides the deleted points (tombstone) and keeps the ones recorded since.
        let history = ChartsHistory(points: ChartsFixture.steady)
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        await deletions.setPending([DeletionTicket(id: DeletionID(rawValue: 7), target: .day(day), localDeleted: 11)])
        let model = DayModel(day: day, history: history, deletions: deletions)
        await model.load()
        #expect(model.points.count == ChartsFixture.steady.count)
        #expect(!model.dayIsGone && model.deletion == .idle)
        #expect(model.canDelete)
        model.askToDelete()
        await model.confirmDelete()?.value
        #expect(await deletions.targets == [.day(day)])
    }

    @Test("A pending day that cannot be read offline shows as pending, not as deletable")
    func unreadablePendingDayShowsPending() async {
        let history = ChartsHistory(points: [])
        await history.setFailing(true)
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        await deletions.setPending([DeletionTicket(id: DeletionID(rawValue: 7), target: .day(day), localDeleted: 11)])
        let model = DayModel(day: day, history: history, deletions: deletions)
        await model.load()
        #expect(model.deletion == .pending && model.dayIsGone && !model.canDelete)
    }
}

/// Records the day-delete lines as "event key=value ..." with sorted keys, without the fixed target field.
private final class DayDeleteLog: DiagnosticsLog, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var events: [String] { lock.withLock { lines } }

    func record(_ event: DiagnosticsEvent) {
        guard case let .string(name)? = event.fields["event"] else { return }
        let extra = event.fields.filter { $0.key != "event" && $0.key != "target" }.sorted { $0.key < $1.key }
            .map { key, value -> String in
                if case let .string(text) = value { return "\(key)=\(text)" }
                return "\(key)=?"
            }
        lock.withLock { lines.append(([name] + extra).joined(separator: " ")) }
    }
}
