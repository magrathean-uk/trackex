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
