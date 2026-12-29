import Foundation
import Synchronization
import Testing
import TrackexHubClient
@testable import Trackex

/// A notification tap: the system's completion is called once and in time, the tap acts at most once.
@Suite @MainActor struct NotificationResponseTests {
    /// A tap's completion whose limit passes when the test says so.
    private final class Answer: Sendable {
        private let calls = Mutex(0)
        private let limit = AsyncStream<Void>.makeStream()

        var count: Int { calls.withLock { $0 } }
        func passLimit() { limit.continuation.finish() }

        func completion() -> BoundedCompletion {
            let stream = limit.stream
            return BoundedCompletion(
                sleep: { _ in
                    for await _ in stream {}
                    try Task.checkCancellation()
                },
                handler: { self.calls.withLock { $0 += 1 } })
        }
    }

    /// A store that opens when the test says so; a failed open followed by the unlock looks the same to a tap.
    @Test func aTapOnAClosedStoreIsAnsweredAtTheLimitAndStillActsOnceItOpens() async {
        let responses = NotificationResponses(), answer = Answer()
        let (store, open) = AsyncStream<Void>.makeStream()
        var acted = 0
        let completion = answer.completion()
        let tap = Task {
            await responses.respond(
                completion,
                ready: {
                    for await _ in store {}
                    return "model"
                },
                act: { _ in acted += 1 })
        }
        answer.passLimit()
        #expect(await LaunchMigrationTests.eventually { answer.count == 1 })
        #expect(acted == 0)
        open.finish()
        await tap.value
        #expect(acted == 1 && answer.count == 1)
    }

    @Test func aStoreOpenInTimeAnswersAfterTheTapActed() async {
        let responses = NotificationResponses(), answer = Answer()
        var acted = 0
        await responses.respond(answer.completion(), ready: { "model" }, act: { _ in
            #expect(answer.count == 0)
            acted += 1
        })
        answer.passLimit()
        #expect(acted == 1 && answer.count == 1)
    }

    @Test func ofTwoWaitingTapsOnlyTheNewestActs() async {
        let responses = NotificationResponses(), first = Answer(), second = Answer()
        let (store, open) = AsyncStream<Void>.makeStream()
        let (other, openOther) = AsyncStream<Void>.makeStream()
        var acted: [Int] = []
        var waiting = 0
        let completions = [first.completion(), second.completion()]
        var taps: [Task<Void, Never>] = []
        for (index, stream) in [store, other].enumerated() {
            taps.append(Task {
                await responses.respond(
                    completions[index],
                    ready: {
                        waiting += 1
                        for await _ in stream {}
                        return index
                    },
                    act: { acted.append($0) })
            })
        }
        #expect(await LaunchMigrationTests.eventually { waiting == 2 })
        open.finish()
        openOther.finish()
        for tap in taps { await tap.value }
        #expect(acted == [1])
        #expect(first.count == 1 && second.count == 1)
    }

    @Test func aFailedOpenKeepsTheTapUntilAResetDropsItAndATapDuringTheResetDoesNothing() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let damaged = NSError(domain: "GRDB.DatabaseError", code: 26)
        let attempts = Mutex(0)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let launcher = ShellLauncher(
            openStore: { _ in
                attempts.withLock { $0 += 1 }
                throw damaged
            },
            assemble: { _ in throw damaged }, marker: ResetMarker(url: directory.appendingPathComponent("reset.json")),
            makeReset: { _, marker, request in
                ResetTrackex(marker: marker, request: request) { step in
                    if step == .eraseFiles { for await _ in gate {} }
                    return step == .eraseWatch ? .noWatch : nil
                }
            })
        launcher.build()
        await launcher.opening?.value
        let responses = NotificationResponses(), answer = Answer()
        var acted = 0
        let completion = answer.completion()
        let tap = Task {
            await responses.respond(completion, ready: { await launcher.modelForTap() }, act: { _ in acted += 1 })
        }
        #expect(await LaunchMigrationTests.eventually { attempts.withLock { $0 } == 2 && launcher.openFailure != nil })
        answer.passLimit()
        #expect(await LaunchMigrationTests.eventually { answer.count == 1 })

        launcher.resetTrackex()
        await tap.value
        #expect(acted == 0 && answer.count == 1)

        let during = Answer()
        await responses.respond(during.completion(), ready: { await launcher.modelForTap() }, act: { _ in acted += 1 })
        #expect(acted == 0 && during.count == 1)
        open.finish()
        #expect(await LaunchMigrationTests.eventually { launcher.reset == nil })
        await launcher.opening?.value
    }
}
