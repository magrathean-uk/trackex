import Foundation
import Testing
@testable import Trackex

/// The exit's delay, held until the test ends it.
private final class HeldDelay: Sendable {
    private let gate = AsyncStream<Void>.makeStream()
    private let began = Locked(false)

    var isWaiting: Bool { began.value }

    func wait(_: Duration) async throws {
        began.mutate { $0 = true }
        for await _ in gate.stream {}
        try Task.checkCancellation()
    }

    func expire() { gate.continuation.finish() }
}

@Suite @MainActor struct ExitInterruptionTests {
    /// The delay ends after the app left the background without becoming active (inactive), or while it is
    /// still there.
    @Test(arguments: [false, true]) func exitsOnlyWhenStillInTheBackground(stayed: Bool) async {
        let delay = HeldDelay()
        let ended = Locked(0), recorded = Locked(0), checked = Locked(0)
        let inBackground = Locked(true)
        let exit = ExitInBackground(
            record: { recorded.mutate { $0 += 1 } }, terminate: { ended.mutate { $0 += 1 } },
            inBackground: {
                checked.mutate { $0 += 1 }
                return inBackground.value
            },
            wait: { try await delay.wait($0) })
        exit.arm()
        exit.appDidEnterBackground()
        #expect(await LaunchMigrationTests.eventually { delay.isWaiting })

        inBackground.mutate { $0 = stayed }
        delay.expire()

        #expect(await LaunchMigrationTests.eventually { checked.value == 1 })
        #expect(ended.value == (stayed ? 1 : 0))
        #expect(recorded.value == (stayed ? 1 : 0))
        #expect(exit.isArmed)
    }

    @Test func goingBackToTheBackgroundAfterAnInterruptedReturnStartsAgain() async {
        let ended = Locked(0), checked = Locked(0)
        let inBackground = Locked(false)
        let exit = ExitInBackground(
            record: {}, terminate: { ended.mutate { $0 += 1 } },
            inBackground: {
                checked.mutate { $0 += 1 }
                return inBackground.value
            },
            wait: { _ in })
        exit.arm()
        exit.appDidEnterBackground()
        #expect(await LaunchMigrationTests.eventually { checked.value == 1 })
        #expect(ended.value == 0)

        inBackground.mutate { $0 = true }
        exit.appDidEnterBackground()
        #expect(await LaunchMigrationTests.eventually { ended.value == 1 })
    }
}
