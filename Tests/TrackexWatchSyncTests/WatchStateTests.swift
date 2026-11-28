import Testing
@testable import TrackexWatchSync

@Suite struct WatchStateTests {
    /// #159: every armed state may record (sample data waits for them); idle, stopped and a lost session cannot.
    @Test func onlyArmedStatesMayRecord() {
        #expect(WatchState.allCases.filter(\.mayRecord) == [.dormant, .full, .zoneSleep])
    }
}
