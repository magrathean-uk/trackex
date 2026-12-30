import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// Build 13 Days states: "Offline" only on a known disconnection, "Hub unreachable" otherwise.
@Suite struct DaysStateTextTests {
    @Test func savedNoticeCause() {
        #expect(DaysStateText.savedReason(.unreachable, offline: true) == "Offline")
        #expect(DaysStateText.savedReason(.unreachable, offline: false) == "Hub unreachable")
        #expect(DaysStateText.savedReason(.slow, offline: true) == "Hub catching up")
        #expect(DaysStateText.savedReason(.notPaired, offline: true).hasPrefix("Pairing needed"))
    }

    @MainActor @Test func emptySuccessIsNotAnError() async {
        let model = DaysModel(history: DaysUITestHistory(base: NoHistory(), mode: .empty), zones: nil, isOffline: { false })
        await model.load()
        #expect(model.phase == .ready && model.days.isEmpty && !model.isSaved)
    }
}

/// A history that is never read: the UI-test stand-ins answer before reaching it.
private struct NoHistory: HistoryReading {
    struct Unused: Error {}
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw Unused() }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw Unused() }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw Unused() }
    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
}
