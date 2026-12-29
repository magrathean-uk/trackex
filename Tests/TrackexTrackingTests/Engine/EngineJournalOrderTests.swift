import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Issue 190: the saved journal is delivered in order, follows one zone observation and retries a failed write from
/// the first pause after every write that worked.
@MainActor
@Suite struct EngineJournalOrderTests {
    /// Covers 900 m to 1100 m north of the track's origin.
    let home = Zone(id: UUID(), name: "home", circle: Fix.zone(north: 1000, radius: 100))

    private func stay(north metres: Double) -> Stay {
        let fix = Fix.sample(at: 0, north: metres)
        return Stay(latitude: fix.latitude, longitude: fix.longitude, altitude: nil, horizontalAccuracy: 5,
                    utcOffsetMinutes: 60, arrivedAt: Fix.time(0))
    }

    private func entry(_ id: Int, north metres: Double) -> PendingCommit {
        PendingCommit(
            id: id, points: [TrackingPipeline.point(from: Fix.sample(at: Double(id), north: metres))], endOfStream: false)
    }

    // MARK: Delivery

    /// One of 64 saved commits fails. The ones before it are confirmed on disk, the rest stay there in order, and both
    /// this process and one started from the file at that moment send the rest once, in order, before anything new.
    @Test(arguments: [0, 1, 32])
    func aFailedEntryKeepsTheRestInOrderInMemoryAndOnDisk(failing: Int) async {
        let ids = Array(1...64)
        let state = MemoryEngineState(EngineSnapshot(bootTime: Fix.bootTime, pending: ids.map { entry($0, north: Double($0)) }))
        let sink = FailingSink(failingCall: failing)
        let source = ScriptedLocationSource([], holdsOpen: true)
        let rig = EngineRig(source, state: state, sink: sink)
        rig.engine.start(launch: .location)
        await rig.settle { rig.diagnostics.states().contains("commit_failed") }
        #expect(sink.seconds == Array(ids[..<failing]))
        #expect(rig.engine.unsent.map(\.id) == Array(ids[failing...]))
        #expect(state.stored?.pending?.map(\.id) == Array(ids[failing...]))
        let line = rig.diagnostics.events(.session).first { $0.fields["state"] == .string("commit_failed") }
        #expect(line?.fields["points"] == .int(64 - failing))
        let atExit = MemoryEngineState(state.stored)

        source.push(Fix.event(at: 100, north: 200))
        await rig.settle { sink.seconds.last == 100 }
        #expect(sink.seconds == ids + [100])
        await rig.settle { state.stored?.pending == nil }
        #expect(rig.engine.unsent.isEmpty)
        rig.engine.stop()

        let next = EngineRig(ScriptedLocationSource([]), state: atExit)
        _ = await next.run(launch: .location)
        #expect(next.sink.points.map(\.timestamp) == ids[failing...].map { Fix.time(Double($0)) })
        #expect(atExit.stored?.pending == nil)
    }

    // MARK: Zones

    enum Late: CaseIterable { case engineObservation, recordingObservation }

    /// The engine observes the zones from its start and again for the recording. One of the two delivers the list from
    /// before the zone was saved only after the other has delivered the zone: no write puts the covered stay or fix
    /// back, so a process that ends right after it leaves neither.
    @Test(arguments: Late.allCases)
    func aLateOlderZoneListNeverRestoresWhatTheZoneCovers(late: Late) async throws {
        let state = WriteLog(EngineSnapshot(bootTime: Fix.bootTime, stay: stay(north: 1000), pending: [
            entry(1, north: 0), entry(2, north: 1000)
        ]))
        let zones = ScriptedZoneObserver([]), sink = RecordingPointSink()
        sink.failures.withLock { $0 = .max }
        zones.holdInitial(late == .engineObservation)
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource([], holdsOpen: true), sink: sink, zones: zones,
            diagnostics: RecordingDiagnostics(), state: state, bootTime: { Fix.bootTime }, now: { Fix.start })
        await settle("the engine's observation") {
            late == .engineObservation ? zones.isWaitingForHeldList : engine.journalZones != nil
        }
        if late == .engineObservation { zones.publish([home]) }
        zones.holdInitial(late == .recordingObservation)
        engine.start(launch: .user)
        if late == .recordingObservation {
            await settle("the recording's observation") { zones.isWaitingForHeldList }
            zones.publish([home])
        } else {
            await settle("the zone") { state.writes.last.map { !covered($0) } ?? false }
        }
        await drainTasks()

        zones.releaseHeld()
        await settle("the zone, in the end") { state.writes.last.map { !covered($0) } ?? false }
        await drainTasks()
        let writes = state.writes
        let first = try #require(writes.firstIndex { !covered($0) })
        #expect(!writes[first...].contains(where: covered), "no write restores what the zone covers")
        #expect(writes.last?.pending?.map(\.id) == [1], "the fix outside stays")
        #expect(engine.stay != nil, "the stay stays open in memory")
        engine.stop()
        zones.endAll()
    }

    private func covered(_ snapshot: EngineSnapshot) -> Bool {
        let set = ZoneSet(circles: [home.circle])
        return (snapshot.pending ?? []).flatMap(\.points).contains { set.contains($0) }
            || snapshot.stay.map { set.contains(Coordinate(latitude: $0.latitude, longitude: $0.longitude)) } == true
    }

    /// The store ends the observation when a read fails. A zone saved after that still scrubs the saved stay, whether or
    /// not a recording was following the zones.
    @Test(arguments: [false, true])
    func aZoneSavedAfterTheObservationEndedStillScrubsTheStay(recording: Bool) async {
        let state = WriteLog(EngineSnapshot(bootTime: Fix.bootTime, stay: stay(north: 1000)))
        let zones = ScriptedZoneObserver([])
        let engine = PhoneTrackingEngine(
            source: ScriptedLocationSource([], holdsOpen: true), sink: RecordingPointSink(), zones: zones,
            diagnostics: RecordingDiagnostics(), state: state, bootTime: { Fix.bootTime }, now: { Fix.start })
        engine.zoneObservationPause = .milliseconds(5)
        if recording { engine.start(launch: .user) }
        await settle("the first list") { engine.journalZones != nil && (!recording || engine.snapshot != nil) }
        let subscriptions = zones.subscriptions
        zones.endAll()
        await settle("observed again") { zones.subscriptions > subscriptions }
        zones.publish([home])
        await settle("scrubbed") { state.writes.last?.stay == nil }
        #expect(engine.snapshot == (recording ? [home] : nil), "a running recording follows the reopened observation")
        engine.stop()
        zones.endAll()
    }

    // MARK: Retries

    /// The pause has grown to its cap when another write works. The next failure is retried after the first pause, and
    /// the capped retry is gone.
    @Test func aFailureAfterASuccessfulWriteIsRetriedAfterTheFirstPause() async {
        let rig = RetryRig(stay: stay(north: 1000))
        await settle("the first write") { rig.idle.state.writes >= 1 }
        rig.idle.state.failNext(.max)
        rig.idle.engine.noteJournalZones([home])
        for _ in 0..<20 where rig.pauses.last != JournalWrites.retryCap {
            let count = rig.pauses.count
            rig.clock.advance(300)
            await settle("the next pause") { rig.clock.installed > count }
        }
        #expect(rig.pauses == [2, 4, 8, 16, 32, 64, 128, 256, 300].map { .seconds($0) })

        rig.idle.state.failNext(0)
        rig.idle.engine.noteJournalZones([home])
        #expect(rig.idle.state.stored?.stay == nil)
        await settle("the capped retry is gone") { rig.clock.pending == 0 }

        rig.idle.state.failNext(1)
        rig.idle.engine.noteJournalZones([])
        await settle("the new retry") { rig.clock.pending == 1 }
        #expect(rig.pauses.last == .seconds(2))
        rig.clock.advance(2)
        await settle("the owed write") { rig.idle.state.stored?.stay != nil }
    }

    /// The old retry's pause is over but its task has not run yet when a write works and the next one fails: the old
    /// task neither makes the owed write nor takes the new retry's place.
    @Test func aRetryOvertakenByASuccessLeavesTheNewOneAlone() async {
        let rig = RetryRig(stay: stay(north: 1000))
        await settle("the first write") { rig.idle.state.writes >= 1 }
        rig.idle.state.failNext(1)
        rig.idle.engine.noteJournalZones([home])
        await settle("the old retry") { rig.clock.pending == 1 }

        rig.clock.advance(2)
        rig.idle.engine.noteJournalZones([home])
        #expect(rig.idle.state.stored?.stay == nil, "written before the old task ran")
        rig.idle.state.failNext(1)
        rig.idle.engine.noteJournalZones([])
        await settle("the new retry") { rig.clock.pending == 1 }
        await drainTasks()
        #expect(rig.pauses == [.seconds(2), .seconds(2)])
        #expect(rig.idle.state.stored?.stay == nil, "the old task did not make the owed write")
        #expect(rig.idle.engine.journalWrites.retry != nil)

        rig.clock.advance(2)
        await settle("the owed write") { rig.idle.state.stored?.stay != nil }
        #expect(rig.clock.pending == 0)
    }
}

/// An idle engine whose journal retries wait on a virtual clock; `pauses` lists the waits it asked for.
@MainActor
private final class RetryRig {
    let idle: IdleEngine
    let clock = VirtualClock(Fix.start)
    private(set) var pauses: [Duration] = []

    init(stay: Stay) {
        idle = IdleEngine(retryBase: .seconds(2), stay: stay)
        idle.engine.journalWrites.pause = { [weak self, clock] duration in
            self?.pauses.append(duration)
            try await clock.wait(duration)
        }
    }
}

/// A state store that keeps every write.
private final class WriteLog: EngineStateStoring {
    private let initial: EngineSnapshot
    private let log = Mutex<[EngineSnapshot]>([])
    init(_ snapshot: EngineSnapshot) { initial = snapshot }
    var writes: [EngineSnapshot] { log.withLock { $0 } }
    func load() throws -> EngineSnapshot? { writes.last ?? initial }
    func save(_ snapshot: EngineSnapshot) throws { log.withLock { $0.append(snapshot) } }
}

/// A sink that refuses one call, counted from 0, and records the times of the points it takes, in seconds.
private final class FailingSink: PointSink {
    private let failingCall: Int
    private let log = Mutex<(calls: Int, seconds: [Int])>((0, []))
    init(failingCall: Int) { self.failingCall = failingCall }
    var seconds: [Int] { log.withLock { $0.seconds } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        try log.withLock { log in
            defer { log.calls += 1 }
            guard log.calls != failingCall else { throw ScriptedFailure() }
            log.seconds += points.map { Int($0.timestamp.timeIntervalSince(Fix.start)) }
        }
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }
}
