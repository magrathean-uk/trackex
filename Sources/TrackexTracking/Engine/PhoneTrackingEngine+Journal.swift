import Foundation
import TrackexCore

/// Launch records and the ordered commit chain with its journal (#143).
extension PhoneTrackingEngine {
    // MARK: Launch

    func recordLaunch(_ reason: LaunchReason, authorization: LocationAuthorization) {
        let boot = bootTime()
        let stored = state.load()?.bootTime ?? storedBootTime
        let launch = LaunchCause.classify(reason: reason, storedBootTime: stored, bootTime: boot)
        storedBootTime = boot
        persist()
        var fields: [String: DiagnosticsValue] = [
            "reason": .string(reason.rawValue),
            "cause": .string(launch.cause.rawValue),
            "after_reboot": .bool(launch.afterReboot),
            "authorization": .string(TrackingPipeline.name(of: authorization)),
            "pid": .int(Int(ProcessInfo.processInfo.processIdentifier))
        ]
        fields.merge(pause.regionFields()) { $1 }
        pause.noteLaunch(reason)
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .launch, fields: fields))
    }

    // MARK: Output

    /// Appends one commit to the ordered chain, after saving it with the stay. The chain's tasks are
    /// unstructured, so cancelling a consumer never interrupts a commit.
    @discardableResult
    func enqueueCommit(_ points: [Point], endOfStream: Bool) -> Task<Void, Never> {
        emittedCount += points.count
        journalIDs += 1
        let commit = Commit(points: points, endOfStream: endOfStream, generation: generation, id: journalIDs)
        // The sink drops interior fixes anyway; one left out of the replay costs at most its rim point, as
        // the replayed edge across the zone is still clipped.
        let kept = points.filter { !zones.contains($0) }
        if !kept.isEmpty || endOfStream {
            journal.append(PendingCommit(id: commit.id, points: kept, endOfStream: endOfStream))
        }
        persist()
        return chain { await self.deliver(commit) }
    }

    /// Sends the previous process's unconfirmed commits once, ahead of anything this one records.
    func replayJournal() {
        guard replayDue else { return }
        replayDue = false
        var line = TrackingPipeline.session("replayed", at: now())
        line.fields["points"] = .int(unsent.reduce(0) { $0 + $1.points.count })
        diagnostics.record(line)
        chain { await self.deliver(nil) }
    }

    @discardableResult
    func chain(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = commits
        let task = Task {
            await previous?.value
            await work()
        }
        commits = task
        return task
    }

    /// Retries failed commits before delivering `commit`. A failure leaves the remaining queue in memory
    /// for the next delivery and in the journal for the next launch.
    func deliver(_ commit: Commit?) async {
        var queue = unsent + (commit.map { [$0] } ?? [])
        unsent = []
        while let next = queue.first {
            do {
                let receipt = try await sink.commit(next.points, origin: .phone, endOfStream: next.endOfStream)
                queue.removeFirst()
                confirmStored(next.id)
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

    /// The sink stored commit `id`: it no longer needs a replay.
    func confirmStored(_ id: Int) {
        let count = journal.count
        journal.removeAll { $0.id == id }
        if journal.count != count { persist() }
    }

    /// Saves the stay and the journal together, in one write.
    func persist() {
        state.save(EngineSnapshot(bootTime: storedBootTime, stay: pipeline.stay, pending: journal.isEmpty ? nil : journal))
    }
}
