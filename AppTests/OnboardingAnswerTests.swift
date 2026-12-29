import Testing
@testable import Trackex

/// A notification centre whose reads can be held open. A read answers with what was so when it began.
private actor Centre {
    private(set) var reads = 0
    private var answer = PermissionAnswer.notAsked
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var awaitingRead: [CheckedContinuation<Void, Never>] = []
    private var isShut = false

    func set(_ answer: PermissionAnswer) { self.answer = answer }
    func hold() { holding = !isShut }
    /// Later reads are not held; the ones already held stay so until `release()`.
    func stopHolding() { holding = false }

    func release() {
        holding = false
        held.forEach { $0.resume() }
        held = []
    }

    /// Returns once a read has begun, or the centre was shut.
    func begun() async {
        if reads > 0 || isShut { return }
        await withCheckedContinuation { awaitingRead.append($0) }
    }

    /// Resumes everything suspended here and holds nothing from now on.
    func shut() {
        isShut = true
        release()
        awaitingRead.forEach { $0.resume() }
        awaitingRead = []
    }

    func read() async -> PermissionAnswer {
        reads += 1
        awaitingRead.forEach { $0.resume() }
        awaitingRead = []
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
    /// Runs `body` with a centre that is shut after it, and before that if it takes too long, so that a read
    /// or a wait that nothing else ends fails the test instead of hanging it.
    private func withCentre(_ body: @MainActor (Centre) async -> Void) async {
        let centre = Centre()
        let limit = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            Issue.record("timed out waiting on the notification centre")
            await centre.shut()
        }
        await body(centre)
        limit.cancel()
        await centre.shut()
    }

    @Test func callersThatArriveTogetherShareOneRead() async {
        await withCentre { centre in
            let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
            await centre.hold()
            let first = Task { await requester.notificationAnswer() }
            await centre.begun()
            let second = Task { await requester.notificationAnswer() }
            for _ in 0..<100 { await Task.yield() }
            await centre.release()
            #expect(await first.value == .notAsked)
            #expect(await second.value == .notAsked)
            #expect(await centre.reads == 1)
        }
    }

    @Test func aLaterEntryReadsAfresh() async {
        await withCentre { centre in
            let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
            await centre.set(.granted)
            #expect(await requester.notificationAnswer() == .granted)
            await centre.set(.refused)
            #expect(await requester.notificationAnswer() == .refused)
            #expect(await centre.reads == 2)
        }
    }

    @Test func aReadBegunBeforeTheAnswerDoesNotOverwriteIt() async {
        await withCentre { centre in
            let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
            await centre.hold()
            let early = Task { await requester.notificationAnswer() }
            await centre.begun()
            await centre.stopHolding()
            #expect(await requester.requestNotifications() == .granted)
            #expect(await requester.notificationAnswer() == .granted)
            await centre.release()
            #expect(await early.value == .granted)
            #expect(await centre.reads == 2)
        }
    }

    /// Read before the prompt, returned after a read that saw a change made after it: neither the old value nor
    /// the prompt's answer may replace that change. The same after an interrupted prompt.
    @Test(arguments: [PermissionAnswer.granted, nil])
    func aLateReadDoesNotBringBackThePromptsAnswer(tapped: PermissionAnswer?) async {
        await withCentre { centre in
            let requester = PermissionRequester(notifications: centre.permission(answers: tapped))
            await centre.hold()
            let early = Task { await requester.notificationAnswer() }
            await centre.begun()
            await centre.stopHolding()
            let prompted = tapped ?? .notAsked
            #expect(await requester.requestNotifications() == prompted)
            #expect(await requester.notificationAnswer() == prompted)
            await centre.set(.refused)
            #expect(await requester.notificationAnswer() == .refused)
            await centre.release()
            #expect(await early.value == .refused)
        }
    }

    @Test func anInterruptedPromptIsNotKeptAsAnAnswer() async {
        await withCentre { centre in
            let requester = PermissionRequester(notifications: centre.permission(answers: nil))
            #expect(await requester.requestNotifications() == .notAsked)
            // Answered afterwards: the next read must see it.
            await centre.set(.granted)
            #expect(await requester.notificationAnswer() == .granted)
        }
    }

    /// The held answer is what the prompt read, for one read only: a change made in the system settings after it
    /// shows at the next one.
    @Test func theAnswerIsKeptForOneReadAndALaterChangeShows() async {
        await withCentre { centre in
            let requester = PermissionRequester(notifications: centre.permission(answers: .granted))
            #expect(await requester.requestNotifications() == .granted)
            await centre.set(.refused)
            #expect(await requester.notificationAnswer() == .granted)
            #expect(await centre.reads == 1)
            #expect(await requester.notificationAnswer() == .refused)
            #expect(await centre.reads == 2)
        }
    }
}
