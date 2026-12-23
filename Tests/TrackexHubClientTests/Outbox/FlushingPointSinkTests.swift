import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// The one-minute window of `PointGathering`, ended by the test.
private final class WindowTimer: Sendable {
    private let waiting = Mutex<[CheckedContinuation<Void, any Error>]>([])

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] _ in
            try await withCheckedThrowingContinuation { continuation in waiting.withLock { $0.append(continuation) } }
        }
    }

    var running: Int { waiting.withLock { $0.count } }

    /// Ends every window begun so far; one that a later flush replaced does nothing.
    func end() {
        let ended = waiting.withLock { continuations -> [CheckedContinuation<Void, any Error>] in
            defer { continuations = [] }
            return continuations
        }
        for continuation in ended { continuation.resume() }
    }
}

@Suite("New points in the background share an upload")
struct FlushingPointSinkTests {
    private let track = outboxTrack(from: 0, count: 30)

    private func makeSink(_ rig: OutboxRig, _ timer: WindowTimer, gathers: Bool = true) -> FlushingPointSink {
        FlushingPointSink(base: rig.store.pointSink, outbox: rig.outbox, gathers: { gathers }, sleep: timer.sleep)
    }

    private func record(_ points: some Sequence<Point>, _ sink: FlushingPointSink, endOfStream: Bool = false) async throws {
        for point in points { _ = try await sink.commit([point], origin: .phone, endOfStream: endOfStream) }
    }

    /// Lets the tasks of the commits run, so that a flush they should not have started would show.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(100)) }

    @Test func pointsOfOneWindowGoOutTogetherWhenItEnds() async throws {
        let rig = try OutboxRig()
        let timer = WindowTimer()
        defer { timer.end() }
        let sink = makeSink(rig, timer)
        // The filter holds the newest point back until the next one arrives, so the first commit stores nothing.
        try await record(track[0..<2], sink)
        try await eventually("the first point goes at once") { await rig.hub.stored.count == 1 && timer.running == 1 }
        await rig.outbox.flush() // The pass that sent it has ended: a running one would take the next points along.
        try await record(track[2..<6], sink)
        try await settle()
        #expect(await rig.hub.calls == [.ingest(1)], "the rest waits for the window")

        timer.end()
        try await eventually("the window's points") { await rig.hub.calls == [.ingest(1), .ingest(4)] }
    }

    @Test func aStopSendsWhatWaits() async throws {
        let rig = try OutboxRig()
        let timer = WindowTimer()
        defer { timer.end() }
        let sink = makeSink(rig, timer)
        try await record(track[0..<2], sink)
        try await eventually("the first point") { await rig.hub.stored.count == 1 }
        await rig.outbox.flush() // The pass that sent it has ended: a running one would take the next points along.
        try await record(track[2..<5], sink)
        _ = try await sink.commit([], origin: .phone, endOfStream: true)
        try await eventually("everything recorded") { await rig.hub.stored.count == 5 }
        #expect(await rig.hub.calls == [.ingest(1), .ingest(4)])
    }

    @Test func enteringAZoneSendsWhatWaits() async throws {
        let rig = try OutboxRig()
        let timer = WindowTimer()
        defer { timer.end() }
        let sink = makeSink(rig, timer)
        try await record(track[0..<2], sink)
        try await eventually("the first point") { await rig.hub.stored.count == 1 }
        await rig.outbox.flush() // The pass that sent it has ended: a running one would take the next points along.
        try await record(track[2..<5], sink)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Synthetic", circle: ZoneCircle(
            centre: track[12].coordinate, radiusMetres: 20)))
        try await record(track[12..<13], sink)
        try await eventually("nothing is left behind") { try await rig.store.pendingPoints().isEmpty }
        #expect(await rig.hub.ingestCalls == 2)
        #expect(await !rig.hub.stored.values.contains { $0.timestamp == track[12].timestamp })
    }

    @Test func manyWaitingPointsDoNotWaitForTheWindow() async throws {
        let rig = try OutboxRig()
        let timer = WindowTimer()
        defer { timer.end() }
        let sink = makeSink(rig, timer)
        try await record(track[0..<2], sink)
        try await eventually("the first point") { await rig.hub.stored.count == 1 }
        await rig.outbox.flush() // The pass that sent it has ended: a running one would take the next points along.
        try await record(track[2..<(2 + PointGathering.enough)], sink)
        try await eventually("sent without the timer") { await rig.hub.stored.count == 1 + PointGathering.enough }
        #expect(await rig.hub.ingestCalls == 2)
    }

    @Test func aWatchBatchAndAPointInTheForegroundNeverWait() async throws {
        let rig = try OutboxRig()
        let timer = WindowTimer()
        defer { timer.end() }
        let background = makeSink(rig, timer)
        for seq in 1...2 {
            var point = track[seq * 5]
            point.source = .watch
            _ = try await background.commit(
                [point], origin: .watch(WatchBatchKey(installID: UUID(), seq: 1)), endOfStream: true)
            try await eventually("Watch batch \(seq)") { await rig.hub.stored.count == seq }
        }
        let front = makeSink(rig, timer, gathers: false)
        try await record(track[0..<1], front)
        for index in 1...3 {
            try await record([track[index]], front)
            try await eventually("point \(index)") { await rig.hub.stored.count == 2 + index }
        }
    }
}
