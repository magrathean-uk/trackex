import Testing
@testable import Trackex

/// A notification centre whose reads can be held open. A read answers with what was so when it began.
private actor Centre {
    private(set) var reads = 0
    private var answer = PermissionAnswer.notAsked
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func set(_ answer: PermissionAnswer) { self.answer = answer }
    func hold() { holding = true }
    /// Later reads are not held; the ones already held stay so until `release()`.
    func stopHolding() { holding = false }

    func release() {
        holding = false
        held.forEach { $0.resume() }
        held = []
    }

    func read() async -> PermissionAnswer {
        reads += 1
        let value = answer
        if holding { await withCheckedContinuation { held.append($0) } }
        return value
    }

    /// The prompt: `answers` is what was tapped, nil when it was interrupted.
    nonisolated func permission(answers: PermissionAnswer?) -> NotificationPermission {
        NotificationPermission(
            read: { await self.read() },
            ask: { if let answers { await self.set(answers) } })
    }
}

/// The notification answer across a cold entry, a re-entry and a prompt.
@Suite @MainActor struct OnboardingAnswerTests {
    private func begun(_ centre: Centre) async {
        while await centre.reads == 0 { await Task.yield() }
    }

    @Test func callersThatArriveTogetherShareOneRead() async {
        let centre = Centre()
        let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
        await centre.hold()
        let first = Task { await requester.notificationAnswer() }
        await begun(centre)
        let second = Task { await requester.notificationAnswer() }
        for _ in 0..<100 { await Task.yield() }
        await centre.release()
        #expect(await first.value == .notAsked)
        #expect(await second.value == .notAsked)
        #expect(await centre.reads == 1)
    }

    @Test func aLaterEntryReadsAfresh() async {
        let centre = Centre()
        let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
        await centre.set(.granted)
        #expect(await requester.notificationAnswer() == .granted)
        await centre.set(.refused)
        #expect(await requester.notificationAnswer() == .refused)
        #expect(await centre.reads == 2)
    }

    @Test func aReadBegunBeforeTheAnswerDoesNotOverwriteIt() async {
        let centre = Centre()
        let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
        await centre.hold()
        let early = Task { await requester.notificationAnswer() }
        await begun(centre)
        await centre.stopHolding()
        #expect(await requester.requestNotifications() == .granted)
        #expect(await requester.notificationAnswer() == .granted)
        await centre.release()
        #expect(await early.value == .granted)
        #expect(await centre.reads == 2)
    }

    @Test func anInterruptedPromptIsNotKeptAsAnAnswer() async {
        let centre = Centre()
        let requester = PermissionRequester(notifications: centre.permission(answers: nil))
        #expect(await requester.requestNotifications() == .notAsked)
        // Answered afterwards: the next read must see it.
        await centre.set(.granted)
        #expect(await requester.notificationAnswer() == .granted)
    }
}
