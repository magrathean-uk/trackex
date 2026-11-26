import Foundation
import TrackexCore

/// Zone sleep, zone observation and the ordered commit chain (N22).
extension PhoneTrackingEngine {
    // MARK: Zone sleep

    func enterSleep(_ candidate: SleepCandidate) {
        sleeps += 1
        let sleep = Sleep(number: sleeps, zones: candidate.zones, circles: candidate.circles, evidence: candidate.fixTime)
        phase = .sleeping(sleep)
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: [
            "transition": .string("enter"), "zones": .int(candidate.circles.count)
        ]))
        let source = source
        let circles = candidate.circles
        sleep.wait = Task { [weak self] in
            var failure: (any Error)?
            do {
                try await source.waitUntilOutside(circles)
            } catch {
                failure = error
            }
            guard let self, case .sleeping(let current) = self.phase, current === sleep else { return }
            if let failure {
                // Any failure resumes tracking: recording too much beats sleeping for ever.
                self.diagnostics.record(DiagnosticsEvent(time: self.now(), kind: .zone, fields: [
                    "transition": .string("wait_failed"), "error": .string("\(type(of: failure))")
                ]))
            }
            self.wake(sleep, trigger: .zoneExit)
        }
        probe?(.sleepRegistered(sleep.number))
    }

    /// Retires `sleep` and opens a stream, if it is still the current sleep. The first accepted wake wins.
    @discardableResult
    func wake(_ sleep: Sleep, trigger: WakeTrigger) -> Bool {
        guard case .sleeping(let current) = phase, current === sleep else { return false }
        sleep.wait?.cancel()
        pipeline.resume()
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .zone, fields: [
            "transition": .string("exit"), "trigger": .string(trigger.rawValue)
        ]))
        diagnostics.record(TrackingPipeline.wake(trigger, at: now()))
        reopen(cause: trigger.rawValue)
        return true
    }

    // MARK: Zone observation

    /// Opens the recording's zone observation; its snapshots apply only while its generation is current.
    func observeZones() {
        endObservation()
        observationEnded = false
        let owner = generation
        let updates = zoneStore.updates()
        zoneObserver = Task { [weak self] in
            for await list in updates {
                guard let self, self.generation == owner else { return }
                self.apply(list)
            }
            guard let self, self.generation == owner else { return }
            self.observationDidEnd()
        }
    }

    func apply(_ list: [Zone]) {
        snapshot = list
        zones = ZoneSet(circles: list.map(\.circle))
        resumeSnapshotWaiters()
        probe?(.snapshotApplied(generation: generation))
        // A member edit ends a probe for good: restoring the record later cannot revive pre-edit evidence.
        if let candidate = probing?.candidate, !Self.unchanged(candidate.zones, in: list) { probing = nil }
        switch phase {
        case .draining(let run, var disposition):
            if let candidate = disposition.candidate, !disposition.invalidated, !Self.unchanged(candidate.zones, in: list) {
                disposition.invalidated = true
                phase = .draining(run, disposition)
            }
        case .sleeping(let sleep):
            if !Self.unchanged(sleep.zones, in: list) { wake(sleep, trigger: .zoneChanged) }
        case .idle, .streaming:
            break
        }
    }

    /// The observation ended: its snapshot is no longer current, and a sleep it owned wakes.
    func observationDidEnd() {
        snapshot = nil
        observationEnded = true
        zones = ZoneSet(circles: [])
        resumeSnapshotWaiters()
        probing = nil
        switch phase {
        case .draining(let run, var disposition):
            if disposition.candidate != nil {
                disposition.invalidated = true
                phase = .draining(run, disposition)
            }
        case .sleeping(let sleep):
            wake(sleep, trigger: .zoneChanged)
        case .idle, .streaming:
            break
        }
    }

    func endObservation() {
        zoneObserver?.cancel()
        zoneObserver = nil
        snapshot = nil
        zones = ZoneSet(circles: [])
        resumeSnapshotWaiters()
    }

    func awaitSnapshot() async {
        guard snapshot == nil, !observationEnded, zoneObserver != nil else { return }
        await withCheckedContinuation { snapshotWaiters.append($0) }
    }

    func resumeSnapshotWaiters() {
        let waiters = snapshotWaiters
        snapshotWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func resumeSettleWaiters() {
        let waiters = settleWaiters.values
        settleWaiters = [:]
        for waiter in waiters { waiter.resume() }
    }

    func resumeIdleWaiters() {
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// Every member record is still present and unchanged (a rename counts as a change).
    static func unchanged(_ members: [Zone], in list: [Zone]) -> Bool {
        members.allSatisfy { member in list.first { $0.id == member.id } == member }
    }

    static func isInsideZone(_ phase: Phase) -> Bool {
        switch phase {
        case .sleeping: true
        case .draining(_, let disposition): disposition.candidate != nil
        case .idle, .streaming: false
        }
    }

    func isIdle(_ phase: Phase) -> Bool {
        if case .idle = phase { return true }
        return false
    }

    func isDraining(_ phase: Phase) -> Bool {
        if case .draining = phase { return true }
        return false
    }

    // MARK: Output

    /// Appends one commit to the ordered chain. The chain's tasks are unstructured, so cancelling a
    /// consumer never interrupts a commit.
    @discardableResult
    func enqueueCommit(_ points: [Point], endOfStream: Bool) -> Task<Void, Never> {
        emittedCount += points.count
        let previous = commits
        let commit = Commit(points: points, endOfStream: endOfStream, generation: generation)
        let task = Task {
            await previous?.value
            await self.deliver(commit)
        }
        commits = task
        return task
    }

    /// Sends the commits that threw earlier, then `commit`, in order. A commit that throws is logged and
    /// kept with the ones after it, so a store that is briefly unavailable (for example before first
    /// unlock) loses nothing and the filter still sees the stream in order.
    func deliver(_ commit: Commit) async {
        var queue = unsent + [commit]
        unsent = []
        while let next = queue.first {
            do {
                let receipt = try await sink.commit(next.points, origin: .phone, endOfStream: next.endOfStream)
                queue.removeFirst()
                if let fix = receipt.insertedPhoneFix { onRecorded?(fix, next.generation == generation) }
            } catch {
                unsent = queue
                diagnostics.record(DiagnosticsEvent(kind: .session, fields: [
                    "state": .string("commit_failed"), "points": .int(queue.reduce(0) { $0 + $1.points.count }),
                    "error": .string("\(error)")
                ]))
                return
            }
        }
    }

    func saveStay() {
        var snapshot = state.load() ?? EngineSnapshot()
        snapshot.stay = pipeline.stay
        state.save(snapshot)
    }
}

/// Adapts the pilot shell's output closure to `PointSink`.
struct OutputPointSink: PointSink {
    let output: PhoneTrackingEngine.Output

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        if !points.isEmpty { await output(points) }
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}

/// No zones, for the pilot shell.
struct NoZones: ZoneStoring {
    func zones() async throws -> [Zone] { [] }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        AsyncStream { continuation in
            continuation.yield([])
            continuation.finish()
        }
    }
}
