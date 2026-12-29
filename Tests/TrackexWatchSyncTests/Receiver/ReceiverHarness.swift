import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// The phone's persisted install identifier (UserDefaults in the app); it survives a relaunch.
final class MemoryInstallStore: WatchInstallStoring {
    private let value = Mutex<UUID?>(nil)
    func load() -> UUID? { value.withLock { $0 } }
    func save(_ id: UUID) { value.withLock { $0 = id } }
    func clear() { value.withLock { $0 = nil } }
}

/// WatchConnectivity's `updateApplicationContext` on the phone: records each context that left the
/// phone with the pending point count the store held at that moment, or fails once when told to.
final class ContextLink: Sendable {
    private struct State {
        var sent: [(context: PhoneContext, pendingAtSend: Int)] = []
        var failNext = false
    }

    private let state = Mutex(State())

    func failNextSend() { state.withLock { $0.failNext = true } }

    var sent: [PhoneContext] { state.withLock { $0.sent.map(\.context) } }
    var pendingAtSend: [Int] { state.withLock { $0.sent.map(\.pendingAtSend) } }
    var last: PhoneContext? { sent.last }

    func send(_ context: PhoneContext, pending: Int) throws {
        try state.withLock { s in
            if s.failNext {
                s.failNext = false
                throw ScriptedFailure()
            }
            s.sent.append((context, pending))
        }
    }
}

/// The phone process dying inside `commit` before its transaction starts.
final class CrashingSink: PointSink {
    private let base: any PointSink
    private let crashNext = Mutex(false)

    init(base: any PointSink) { self.base = base }

    func crashBeforeNextCommit() { crashNext.withLock { $0 = true } }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let crash = crashNext.withLock { value in defer { value = false }; return value }
        if crash { throw ScriptedFailure() }
        return try await base.commit(points, origin: origin, endOfStream: endOfStream)
    }

    func ackedSeq(installID: UUID) async throws -> Int { try await base.ackedSeq(installID: installID) }

    func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        try await base.raiseFloor(installID: installID, ackedThrough: ackedThrough)
    }
}

/// One phone process: a store opened on the database file, its sink and the receiver.
struct PhoneProcess {
    let store: PhoneStore
    let sink: CrashingSink
    let receiver: PhoneWatchReceiver
}

/// A watch and a phone with a real GRDB store on disk. The phone can be relaunched (a new process on the
/// same database file and install store); the watch keeps its queue in memory across restarts.
final class ReceiverHarness {
    let directory: URL
    let installs = MemoryInstallStore()
    let link = ContextLink()
    let watchStorage: MemoryPersistence
    private(set) var watch: WatchBatchQueue
    private(set) var phone: PhoneProcess

    private var databaseName = "trackex.sqlite"
    var databasePath: String { directory.appendingPathComponent(databaseName).path }

    /// `witnessed`: the watch keeps a witness outside its queue (#88).
    init(zones: [ZoneCircle] = [], witnessed: Bool = false) async throws {
        watchStorage = MemoryPersistence(witnessed: witnessed)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-receiver-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        watch = try WatchBatchQueue(persistence: watchStorage)
        let store = try PhoneStore(path: directory.appendingPathComponent("trackex.sqlite").path)
        for circle in zones {
            try await store.zoneStore.save(Zone(id: UUID(), name: "Zone", circle: circle))
        }
        phone = Self.process(store: store, installs: installs, link: link)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private static func process(store: PhoneStore, installs: MemoryInstallStore, link: ContextLink) -> PhoneProcess {
        let sink = CrashingSink(base: store.pointSink)
        let publisher = PhoneContextPublisher(staleAfterSeconds: 300, configVersion: 1) { context in
            try link.send(context, pending: try await store.pendingPoints().count)
        }
        return PhoneProcess(store: store, sink: sink, receiver: PhoneWatchReceiver(sink: sink, publisher: publisher, installs: installs))
    }

    /// A new phone process on the same database, not yet launched.
    func relaunchPhone() throws {
        phone = Self.process(store: try PhoneStore(path: databasePath), installs: installs, link: link)
    }

    /// The launch republish with the stored zones.
    @discardableResult
    func launchPhone() async throws -> PhoneContext {
        try await phone.receiver.launch(zones: storedZones())
    }

    func storedZones() async throws -> [ZoneCircle] {
        try await phone.store.zoneStore.zones().map(\.circle)
    }

    /// The phone app deleted and reinstalled: a new empty database and no stored install, same watch.
    func resetPhone() throws {
        databaseName = "trackex-\(UUID().uuidString).sqlite"
        installs.clear()
        phone = Self.process(store: try PhoneStore(path: databasePath), installs: installs, link: link)
    }

    func restartWatch() throws { watch = try WatchBatchQueue(persistence: watchStorage) }

    /// The watch records points and seals them into one batch.
    func seal(_ points: [Point]) async throws -> WatchBatch {
        try await watch.append(points)
        let batches = try await watch.seal()
        #expect(batches.count == 1)
        return batches[0]
    }

    /// `transferUserInfo`: encoded on the watch, decoded and received on the phone.
    @discardableResult
    func transfer(_ batch: WatchBatch) async throws -> PointSinkReceipt {
        try await phone.receiver.receive(payload: WatchPayloadCodec.encode(batch))
    }

    /// The phone's latest context reaches the watch, which deletes acknowledged batches.
    func deliverLatestContext() async throws {
        guard let context = link.last else { return }
        let received = try WatchPayloadCodec.decodePhoneContext(WatchPayloadCodec.encode(context))
        try await watch.acknowledge(received.ack)
    }

    /// The watch resends every unacknowledged batch with no outstanding transfer.
    func resendUnacknowledged() async throws {
        for batch in await watch.batchesToSend(outstanding: []) { try await transfer(batch) }
    }

    func expected(_ points: [Point]) async -> [Point] {
        let install = await watch.installID.uuidString
        return points.map { var point = $0; point.uploadDeviceID = install; return point }
    }

    func pending() async throws -> [Point] { try await phone.store.pendingPoints() }

    /// Every pending point goes into outbox batch operations; returns their points in order.
    func outboxPoints() async throws -> [Point] {
        var points: [Point] = []
        while let operation = try await phone.store.formBatch() {
            points += try await phone.store.batchPoints(operation.id)
        }
        return points
    }
}

/// Watch points one second apart along a line north (about 1.1 m per point).
func watchTrack(_ range: Range<Int>) -> [Point] { range.map { watchPoint($0) } }
