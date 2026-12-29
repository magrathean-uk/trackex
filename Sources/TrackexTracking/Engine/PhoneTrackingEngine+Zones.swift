import Foundation
import TrackexCore

/// Zone sleep and zone observation (N22).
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

    /// Opens the recording's zone observation; its first list was read after the recording started.
    func observeZones() {
        endObservation()
        openZoneObservation()
        recordingObservesZones = true
    }

    /// Replaces the zone observation. There is one at a time, for the life of the engine, and it alone gives the
    /// zones to the recording and to the saved journal and stay: with two, a list one of them delivered late could
    /// put back a saved stay that a zone from the other had just covered. A list a retired observation still
    /// delivers is ignored; the new one reads the store afterwards, so it is never older. The retired list no longer
    /// authorises a write: the journal is owed until the new observation's first list.
    func openZoneObservation() {
        zoneObserver?.cancel()
        journalZones = nil
        zoneObservations += 1
        let number = zoneObservations
        let updates = zoneStore.updates()
        zoneObserver = Task { [weak self] in
            for await list in updates {
                guard let self, self.zoneObservations == number else { return }
                if self.recordingObservesZones { self.apply(list) } else { self.noteJournalZones(list) }
            }
            guard let self, self.zoneObservations == number else { return }
            // Before the recording goes on: a zone may be saved from now on without this engine seeing it.
            self.journalZones = nil
            if self.recordingObservesZones { self.observationDidEnd() }
            self.reopenZoneObservation()
        }
    }

    /// The store ended the observation (a failed read): after a pause another one follows the zones for the saved
    /// journal, the stay and a recording still running, which goes on without zones until its first list; no fix or stay
    /// is saved until then.
    func reopenZoneObservation() {
        let number = zoneObservations, pause = zoneObservationPause
        zoneObserver = Task { [weak self] in
            try? await Task.sleep(for: pause)
            guard let self, self.zoneObservations == number else { return }
            self.openZoneObservation()
        }
    }

    func apply(_ list: [Zone]) {
        snapshot = list
        zones = ZoneSet(circles: list.map(\.circle))
        noteJournalZones(list)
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

    /// The observation ended: its snapshot is no longer current, and a sleep it owned wakes. The recording keeps
    /// following, so the reopened observation's lists reach it. Its events do not wait for one: the list is empty,
    /// not nil.
    func observationDidEnd() {
        snapshot = []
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

    /// The recording no longer follows the zones; the observation goes on for the saved journal and stay.
    func endObservation() {
        recordingObservesZones = false
        snapshot = nil
        zones = ZoneSet(circles: [])
        resumeSnapshotWaiters()
    }

    func awaitSnapshot() async {
        guard snapshot == nil, recordingObservesZones else { return }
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
}
