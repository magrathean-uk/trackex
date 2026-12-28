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

    /// The task that asked is cancelled while its read waits, as when the screen goes: the read goes on, uncancelled.
    @Test func aReadOutlivesTheTaskThatAskedForIt() async {
        let store = store, screen = screen, reload = reload
        var readWasCancelled: Bool?
        let visit = Task { @MainActor in
            reload.request({
                let value = await store.read()
                readWasCancelled = Task.isCancelled
                return value
            }, publish: { screen.shown.append($0) })
            while !Task.isCancelled { await Task.yield() }
        }
        await settle()
        #expect(store.started == 1)
        visit.cancel()
        await visit.value
        store.answer(1)
        await settle()
        #expect(readWasCancelled == false)
        #expect(screen.shown == [1])
    }
}

/// What Settings reads for each event (#72), counted with readers that answer at once or when the test lets them.
@MainActor @Suite struct SettingsCountsTests {
    @MainActor private final class Reader {
        var value: Int?
        var reads = 0
        var holds = false
        var waiting: [CheckedContinuation<Void, Never>] = []

        init(_ value: Int?) { self.value = value }

        func read() async -> Int? {
            reads += 1
            let seen = value
            if holds { await withCheckedContinuation { waiting.append($0) } }
            return seen
        }

        func release() {
            holds = false
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private let zones = Reader(2), batches = Reader(0)
    private let counts = SettingsCounts()

    private func handle(_ events: SettingsCounts.Event...) {
        let zones = zones, batches = batches
        for event in events {
            counts.handle(event, reading: .init(zones: { await zones.read() }, watchBatches: { await batches.read() }))
        }
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func openingSettingsReadsEachCountOnce() async {
        handle(.appeared)
        await settle()
        #expect(zones.reads == 1 && batches.reads == 1)
        #expect(counts.zones == 2 && counts.watchBatches == 0)
    }

    @Test func everyOtherEventReadsOnlyWhatItCanChange() async {
        let expected: [SettingsCounts.Event: [Int]] = [
            .appeared: [1, 1], .foreground: [0, 1], .zonesClosed: [1, 0], .zonesSettled: [1, 0], .watchContext: [0, 1],
            .watchAcknowledged: [0, 1], .outboxChanged: [0, 1]
        ]
        for event in SettingsCounts.Event.allCases {
            zones.reads = 0
            batches.reads = 0
            handle(event)
            await settle()
            #expect([zones.reads, batches.reads] == expected[event], "\(event)")
        }
    }

    /// A commit raises three events at once; the count is read once.
    @Test func eventsOfOneCommitShareARead() async {
        handle(.watchContext, .watchAcknowledged, .outboxChanged)
        await settle()
        #expect(batches.reads == 1 && zones.reads == 0)
    }

    /// Settings is left for Zones while its first read waits; a zone is added there, and the old count never shows.
    @Test func leavingWhileAReadWaitsAndComingBackAfterAnEditShowsTheEdit() async {
        zones.holds = true
        handle(.appeared)
        await settle()
        zones.value = 3
        handle(.appeared, .zonesClosed)
        await settle()
        #expect(zones.reads == 1 && counts.zones == nil)
        zones.release()
        await settle()
        #expect(zones.reads == 2 && counts.zones == 3)
    }

    @Test func aFailedReadSaysTheCountIsUnknown() async {
        handle(.appeared)
        await settle()
        zones.value = nil
        handle(.zonesClosed)
        await settle()
        #expect(counts.zones == nil && counts.watchBatches == 0)
    }
}
