import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexTracking

/// Issues 190 and 164: once a zone observation ends or is replaced, its last list no longer authorises a write of a
/// saved fix or stay. The write is owed until the replacement's first list.
@MainActor
@Suite struct JournalObservationGapTests {
    /// Covers 900 m to 1100 m north of the track's origin.
    let home = Zone(id: UUID(), name: "home", circle: Fix.zone(north: 1000, radius: 100))
    /// Covers none of the track. It tells the first list apart from the empty one of an ended observation.
    let far = Zone(id: UUID(), name: "far", circle: Fix.zone(north: 5000, radius: 100))

    /// A running recording loses its observation and then admits a fix and a stay that a new zone covers. No write
    /// exposes them, neither in the pause nor while the replacement's first list is suspended. The fix outside and every
    /// admitted commit are kept, and the owed write is made with the list.
    @Test func anEndedObservationHoldsTheJournalUntilTheReplacementsFirstList() async {
        let rig = GapRig(zones: [far])
        rig.sink.failures.withLock { $0 = .max }
        rig.engine.zoneObservationPause = .seconds(3600)
        rig.engine.start(launch: .user)
        rig.source.push(Fix.event(at: 0, north: 0))
        await settle("the fix outside is saved") { rig.state.saved(second: 0) }
        let lastGood = rig.state.writes.count

        rig.zones.endAll()
        await settle("the observation ended") { rig.engine.snapshot == [] }
        rig.zones.publish([far, home])
        rig.source.push(Fix.event(at: 100, north: 1000), .stationary(true))
        await settle("the covered stay") { rig.engine.stay != nil && rig.engine.journal.count >= 2 }
        await drainTasks()
        #expect(rig.state.writes.count == lastGood, "nothing is written in the pause")

        rig.zones.holdInitial(true)
        rig.engine.openZoneObservation()
        await settle("the replacement is suspended") { rig.zones.isWaitingForHeldList }
        await rig.forceRetryAndPersist()
        #expect(rig.state.writes.count == lastGood, "nothing is written while the first list is suspended")
        #expect(rig.engine.journalWrites.dirty, "the write is owed")
        #expect(rig.engine.isRunning)
        await rig.engine.commits?.value
        let admitted = rig.engine.unsent.flatMap(\.points)
        #expect(admitted.contains { $0.timestamp == Fix.time(100) })

        rig.zones.releaseHeld()
        await settle("the owed write") { !rig.engine.journalWrites.dirty }
        #expect(rig.state.writes.count > lastGood)
        #expect(!rig.state.writes[lastGood...].contains(where: covered))
        #expect(rig.state.saved(second: 0), "the fix outside stays")
        #expect(rig.engine.stay != nil, "the stay stays open in memory")

        rig.sink.failures.withLock { $0 = 0 }
        rig.engine.stop()
        await rig.engine.finished()
        #expect(rig.sink.points == admitted, "everything admitted is delivered, in order")
        #expect(rig.state.writes.last?.pending == nil)
        #expect(!rig.state.writes[lastGood...].contains(where: covered))
        rig.zones.endAll()
    }

    /// The same with recording stopped and a state saved by an earlier process.
    @Test func anIdleEngineHoldsTheSavedStateAfterItsObservationEnded() async {
        let rig = GapRig(zones: [far], stored: stored)
        rig.engine.zoneObservationPause = .seconds(3600)
        await settle("the first list") { rig.state.writes.count == 1 }
        let observer = rig.engine.zoneObserver

        rig.zones.endAll()
        await settle("the observation ended") { rig.engine.zoneObserver != observer }
        rig.zones.publish([far, home])
        await rig.forceRetryAndPersist()
        #expect(rig.state.writes.count == 1, "nothing is written in the pause")

        rig.zones.holdInitial(true)
        rig.engine.openZoneObservation()
        await settle("the replacement is suspended") { rig.zones.isWaitingForHeldList }
        await rig.forceRetryAndPersist()
        #expect(rig.state.writes.count == 1, "the last durable state stays as it was")
        #expect(rig.engine.journalWrites.dirty)

        rig.zones.releaseHeld()
        await settle("the owed write") { !rig.engine.journalWrites.dirty }
        #expect(rig.state.writes.last.map(covered) == false)
        #expect(rig.state.writes.last?.pending?.map(\.id) == [1])
        rig.zones.endAll()
    }

    /// A recording start replaces the observation, and a zone added just before has reached neither.
    @Test func aRecordingStartHoldsTheJournalUntilItsObservationsFirstList() async {
        let rig = GapRig(zones: [far], stored: stored)
        rig.sink.failures.withLock { $0 = .max }
        await settle("the engine's list") { rig.state.writes.count == 1 }

        rig.zones.holdInitial(true)
        rig.zones.publish([far, home])
        rig.engine.start(launch: .user)
        await settle("the recording's observation is suspended") { rig.zones.isWaitingForHeldList }
        await rig.forceRetryAndPersist()
        #expect(rig.state.writes.count == 1, "the retired list authorises no write")
        #expect(rig.engine.journalWrites.dirty)

        await rig.engine.commits?.value
        rig.zones.releaseHeld()
        await settle("the owed write") { !rig.engine.journalWrites.dirty }
        #expect(rig.state.writes.last.map(covered) == false)
        #expect(rig.state.writes.last?.pending?.map(\.id) == [1])
        #expect(rig.engine.unsent.map(\.id) == [1, 2], "delivery keeps both")
        #expect(rig.engine.isRunning)
        rig.engine.stop()
        rig.zones.endAll()
    }

    /// A stay and a fix inside `home`, and a fix outside, as saved before the zone existed.
    private var stored: EngineSnapshot {
        let inside = Fix.sample(at: 2, north: 1000)
        return EngineSnapshot(
            bootTime: Fix.bootTime,
            stay: Stay(latitude: inside.latitude, longitude: inside.longitude, altitude: nil, horizontalAccuracy: 5,
                       utcOffsetMinutes: 60, arrivedAt: inside.timestamp),
            pending: [
                PendingCommit(id: 1, points: [TrackingPipeline.point(from: Fix.sample(at: 1, north: 0))], endOfStream: false),
                PendingCommit(id: 2, points: [TrackingPipeline.point(from: inside)], endOfStream: false)
            ])
    }

    private func covered(_ snapshot: EngineSnapshot) -> Bool {
        let set = ZoneSet(circles: [home.circle])
        return (snapshot.pending ?? []).flatMap(\.points).contains { set.contains($0) }
            || snapshot.stay.map { set.contains(Coordinate(latitude: $0.latitude, longitude: $0.longitude)) } == true
    }
}

/// An engine over a scripted zone observer, with every write of its state kept.
@MainActor
private struct GapRig {
    let source = ScriptedLocationSource([], holdsOpen: true)
    let sink = RecordingPointSink()
    let zones: ScriptedZoneObserver
    let state: GapWriteLog
    let engine: PhoneTrackingEngine

    init(zones list: [Zone], stored: EngineSnapshot? = nil) {
        zones = ScriptedZoneObserver(list)
        state = GapWriteLog(stored)
        engine = PhoneTrackingEngine(
            source: source, sink: sink, zones: zones, diagnostics: RecordingDiagnostics(), state: state,
            bootTime: { Fix.bootTime }, now: { Fix.start })
    }

    /// Runs the owed-write retry at once, then asks for the write again.
    func forceRetryAndPersist() async {
        engine.journalWrites.dirty = true
        engine.journalWrites.pause = { _ in }
        engine.scheduleJournalRetry()
        await settle("the retry ran") { engine.journalWrites.retry == nil }
        engine.persist()
    }
}

private final class GapWriteLog: EngineStateStoring {
    private let initial: EngineSnapshot?
    private let log = Mutex<[EngineSnapshot]>([])
    init(_ snapshot: EngineSnapshot?) { initial = snapshot }
    var writes: [EngineSnapshot] { log.withLock { $0 } }
    func saved(second: TimeInterval) -> Bool {
        (writes.last?.pending ?? []).flatMap(\.points).contains { $0.timestamp == Fix.time(second) }
    }
    func load() throws -> EngineSnapshot? { writes.last ?? initial }
    func save(_ snapshot: EngineSnapshot) throws { log.withLock { $0.append(snapshot) } }
}
