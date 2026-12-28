import Foundation
import Testing
import TrackexWatchSync

/// The Settings counts (#72): events in a row share a read, and a slow one never brings back an older value.
@MainActor @Suite struct CoalescedReloadTests {
    /// A store whose reads wait until the test answers them, oldest first.
    @MainActor private final class Store {
        private(set) var started = 0
        private var waiting: [CheckedContinuation<Int?, Never>] = []

        func read() async -> Int? {
            started += 1
            return await withCheckedContinuation { waiting.append($0) }
        }

        func answer(_ value: Int?) { waiting.removeFirst().resume(returning: value) }
    }

    private let store = Store()
    private let reload = CoalescedReload()

    @MainActor private final class Screen {
        var shown: [Int?] = []
    }

    private let screen = Screen()

    private func ask() {
        let store = store, screen = screen
        reload.request({ await store.read() }, publish: { screen.shown.append($0) })
    }

    /// Lets every task that can run do so; the reads themselves only end when the test answers them.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func requestsBeforeAReadBeginsShareIt() async {
        ask()
        ask()
        ask()
        await settle()
        #expect(store.started == 1)
        store.answer(3)
        await settle()
        #expect(store.started == 1)
        #expect(screen.shown == [3])
    }

    @Test func eventsDuringAReadCostOneMoreAndTheOlderValueIsNotShown() async {
        ask()
        await settle()
        // Two edits while the first read still waits on the store: it may hold the value from before them.
        ask()
        ask()
        await settle()
        #expect(store.started == 1, "one read at a time")
        store.answer(1)
        await settle()
        #expect(store.started == 2)
        #expect(screen.shown.isEmpty)
        store.answer(2)
        await settle()
        #expect(store.started == 2)
        #expect(screen.shown == [2])
    }

    @Test func aFailedReadIsShownOnlyWhenItIsTheNewest() async {
        ask()
        await settle()
        ask()
        store.answer(nil)
        await settle()
        #expect(screen.shown.isEmpty, "a newer read is on its way")
        store.answer(4)
        await settle()
        #expect(screen.shown == [4])
        ask()
        await settle()
        store.answer(nil)
        await settle()
        #expect(screen.shown == [4, nil], "the count can no longer be read")
    }

    @Test func aLaterEventReadsAgain() async {
        for value in 1...3 {
            ask()
            await settle()
            store.answer(value)
            await settle()
        }
        #expect(store.started == 3)
        #expect(screen.shown == [1, 2, 3])
    }

    /// Leaving the screen cancels its task, not the read; coming back after an edit reads once more.
    @Test func leavingWhileAReadWaitsAndComingBackShowsTheEdit() async {
        let visit = Task { ask() }
        await visit.value
        visit.cancel()
        await settle()
        #expect(store.started == 1)
        ask()
        store.answer(1)
        await settle()
        store.answer(2)
        await settle()
        #expect(store.started == 2)
        #expect(screen.shown == [2])
    }
}
