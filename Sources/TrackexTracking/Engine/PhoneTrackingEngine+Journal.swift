import Foundation
import TrackexCore

/// Launch records and the ordered commit chain with its journal (#143).
extension PhoneTrackingEngine {
    // MARK: Launch

    func recordLaunch(_ reason: LaunchReason, authorization: LocationAuthorization) {
        let boot = bootTime()
        _ = recoverState()
        let launch = LaunchCause.classify(reason: reason, storedBootTime: storedBootTime, bootTime: boot)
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
        if let refresh = backgroundRefresh() {
            fields["background_refresh"] = .string(refresh.rawValue)
            loggedRefresh = refresh
        }
        pause.noteLaunch(reason)
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .launch, fields: fields))
    }

    // MARK: Output

    /// Appends one commit to the ordered chain, after saving it with the stay. The chain's tasks are
    /// unstructured, so cancelling a consumer never interrupts a commit. When the save fails (logged by `persist`)
    /// the commit is still sent: the store's transaction is the other durable home, and holding the points back
    /// would lose them to the same process exit.
    @discardableResult
    func enqueueCommit(_ points: [Point], endOfStream: Bool) -> Task<Void, Never> {
        // A state readable only now may owe a break: it goes on these points, after the replay of its commits.
        _ = recoverState()
        var points = points
        if breakOwed, !points.isEmpty {
            // Cleared in the same write that saves the point carrying it.
            points[0].breakBefore = true
            breakOwed = false
        }
        emittedCount += points.count
        journalIDs += 1
        let commit = Commit(points: points, endOfStream: endOfStream, generation: generation, id: journalIDs)
        // `persist` drops the withheld fixes before writing; an interior one left out of the replay costs at most its
        // rim point, as the replayed edge across the zone is still clipped.
        journal.append(PendingCommit(id: commit.id, points: points, endOfStream: endOfStream))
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
        let queue = unsent + (commit.map { [$0] } ?? [])
        unsent = []
        for (index, next) in queue.enumerated() {
            do {
                let receipt = try await sink.commit(next.points, origin: .phone, endOfStream: next.endOfStream)
                confirmStored(next.id)
                if receipt.droppedWithoutDate > 0 {
                    diagnostics.record(DiagnosticsEvent(kind: .session, fields: [
                        "state": .string("points_without_date"), "points": .int(receipt.droppedWithoutDate)
                    ]))
                }
                if let fix = receipt.insertedPhoneFix { onRecorded?(fix, next.generation == generation) }
            } catch {
                // Commits recovered while this one was out come after it, never instead of it.
                let left = queue[index...]
                unsent = left + unsent
                diagnostics.record(DiagnosticsEvent(kind: .session, fields: [
                    "state": .string("commit_failed"), "points": .int(left.reduce(0) { $0 + $1.points.count }),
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

    /// Saves the stay and the journal together, in one write, with every position the latest zones withhold removed from
    /// both. Writes nothing while the stored state has not been read. Without a current zone list (before the first one,
    /// and from the end or replacement of an observation until the next one's first) it writes only while there is no
    /// stay and no point in the journal: an end of stream without points holds no position and must outlast the
    /// process. A zone may cover any other stay or fix, so a mixed journal is held whole (round 3 high 1). A write held
    /// back is owed (`journalWrites.dirty`) and made when the list comes.
    /// A failed write stays owed and is retried with a growing pause up to `JournalWrites.retryCap`, also while nothing
    /// else happens, and a snapshot equal to the last one written is not written again (round 3 high 4).
    /// Returns whether the state on disk is now this snapshot.
    @discardableResult
    func persist() -> Bool {
        guard recoverState() else { return false }
        guard journalZones != nil || (pipeline.stay == nil && journal.allSatisfy(\.points.isEmpty)) else {
            journalWrites.dirty = true
            return false
        }
        scrubJournal()
        let stay = savedStay
        // The pipeline's owed break, and the one for a stay left out, are read here and never moved into `breakOwed`,
        // so this process gives each to one point and a later one finds one flag.
        let owed = breakOwed || pipeline.owesBreak || (stay == nil && pipeline.stay != nil)
        let snapshot = EngineSnapshot(
            bootTime: storedBootTime, stay: stay, pending: journal.isEmpty ? nil : journal,
            breakOwed: owed ? true : nil)
        if snapshot == journalWrites.lastWritten, !journalWrites.dirty { return true }
        do {
            try state.save(snapshot)
            journalWrites.lastWritten = snapshot
            journalWrites.dirty = false
            journalWrites.nextDelay = nil
            // Its pause belongs to the failures before this write: a new failure starts from the first pause again.
            journalWrites.retry?.cancel()
            journalWrites.retry = nil
            if journalWriteFailing { diagnostics.record(TrackingPipeline.session("journal_saved", at: now())) }
            journalWriteFailing = false
            return true
        } catch {
            if !journalWriteFailing {
                var line = TrackingPipeline.session("journal_save_failed", at: now())
                line.fields["error"] = .string("\(type(of: error))")
                diagnostics.record(line)
            }
            journalWriteFailing = true
            journalWrites.dirty = true
            scheduleJournalRetry()
            return false
        }
    }

    /// One pending retry of an owed write at a time; each failure doubles the pause, up to the cap. A write that
    /// succeeds meanwhile cancels it, and a cancelled one touches nothing: a later retry may have taken its place.
    func scheduleJournalRetry() {
        guard journalWrites.retry == nil else { return }
        let delay = journalWrites.nextDelay ?? journalWrites.retryBase
        journalWrites.nextDelay = min(delay * 2, JournalWrites.retryCap)
        let pause = journalWrites.pause
        journalWrites.retry = Task { [weak self] in
            try? await pause(delay)
            guard let self, !Task.isCancelled else { return }
            self.journalWrites.retry = nil
            if self.journalWrites.dirty { self.persist() }
        }
    }

    // MARK: Recovery and zones

    /// Reads a stored state that was unreadable so far. The previous process's commits go ahead of this one's,
    /// and its stay is taken while no event has gone through the pipeline. False while it is still unreadable.
    func recoverState() -> Bool {
        guard !stateRecovered else { return true }
        let stored: EngineSnapshot?
        do {
            stored = try state.load()
        } catch {
            if !stateUnreadableLogged {
                var line = TrackingPipeline.session("journal_unreadable", at: now())
                line.fields["error"] = .string("\(type(of: error))")
                diagnostics.record(line)
            }
            stateUnreadableLogged = true
            return false
        }
        stateRecovered = true
        if storedBootTime == nil { storedBootTime = stored?.bootTime }
        // Kept whatever events came first, until a point takes it. Once this process has sent a point, the place for
        // it has passed.
        if emittedCount == 0, stored?.breakOwed == true { breakOwed = true }
        if pipelineUntouched, pipeline.stay == nil, let stay = stored?.stay { pipeline = TrackingPipeline(stay: stay) }
        let earlier = (stored?.pending ?? []).map { entry -> PendingCommit in
            journalIDs += 1
            return PendingCommit(id: journalIDs, points: entry.points, endOfStream: entry.endOfStream)
        }
        var line = TrackingPipeline.session("journal_recovered", at: now())
        line.fields["points"] = .int(earlier.reduce(0) { $0 + $1.points.count })
        diagnostics.record(line)
        guard !earlier.isEmpty else { return true }
        journal = earlier + journal
        unsent = earlier.map { Commit(points: $0.points, endOfStream: $0.endOfStream, generation: -1, id: $0.id) } + unsent
        replayDue = true
        // Recovered mid-recording (inside `persist` before a new commit is chained): the replay goes first.
        if zonesSettled() { replayJournal() }
        return true
    }

    /// The zones every write is scrubbed against: the latest list of the current zone observation. No write
    /// with a stay or a fix happens without one.
    var writeZones: ZoneSet { journalZones ?? ZoneSet(circles: []) }

    /// The stay as saved: none while the latest zones withhold its position (`ZoneSet.withholds`).
    var savedStay: Stay? {
        guard let stay = pipeline.stay else { return nil }
        return writeZones.withholds(TrackingPipeline.marker(.left, at: stay.arrivedAt, place: stay)) ? nil : stay
    }

    /// Removes every fix the latest zones withhold from the journal; an entry left with nothing and no end of stream
    /// goes. The in-memory commits keep their fixes: the sink applies the zones itself. A break on a removed fix passes
    /// to the next one kept, and stays owed when there is none, or a replay would join the route across it. A removed
    /// fix that only may be inside breaks the route itself, as the replayed edge there is not clipped.
    func scrubJournal() {
        let zones = writeZones
        guard !zones.isEmpty else { return }
        var passed = false
        journal = journal.compactMap { entry in
            var entry = entry
            entry.points = entry.points.compactMap { fix in
                guard !zones.withholds(fix) else {
                    passed = passed || fix.breakBefore || !zones.contains(fix)
                    return nil
                }
                var fix = fix
                fix.breakBefore = fix.breakBefore || passed
                passed = false
                return fix
            }
            return entry.points.isEmpty && !entry.endOfStream ? nil : entry
        }
        if passed { breakOwed = true }
    }

    /// A new zone list: rewrites the saved state when it differs from the last snapshot written (a zone now covers
    /// a saved fix or the stay), or a write is owed. A state not read yet is read first, so a zone saved after a
    /// launch before first unlock still reaches what the file holds.
    func noteJournalZones(_ list: [Zone]) {
        journalZones = ZoneSet(circles: list.map(\.circle))
        guard recoverState() else { return }
        persist()
    }
}

/// What the engine still owes the state file.
struct JournalWrites {
    static let retryCap: Duration = .seconds(300)

    /// A write was held back or failed and no snapshot has been written since.
    var dirty = false
    /// The last snapshot actually written; nil before the first write of this process.
    var lastWritten: EngineSnapshot?
    var retry: Task<Void, Never>?
    /// The first retry's pause; tests shorten it.
    var retryBase: Duration = .seconds(2)
    var nextDelay: Duration?
    /// Waits before a retry; tests hold it.
    var pause: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}
