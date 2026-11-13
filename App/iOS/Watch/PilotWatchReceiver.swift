import Foundation
import Synchronization
import TrackexCore
import TrackexTracking
import TrackexWatchSync

/// Where the pilot receiver keeps `currentInstallID` between launches.
protocol InstallIDStoring: Sendable {
    func load() -> UUID?
    func save(_ id: UUID)
}

struct UserDefaultsInstallIDStore: InstallIDStoring, @unchecked Sendable {
    static let key = "pilot.currentInstallID"
    let defaults: UserDefaults

    func load() -> UUID? { defaults.string(forKey: Self.key).flatMap(UUID.init(uuidString:)) }
    func save(_ id: UUID) { defaults.set(id.uuidString, forKey: Self.key) }
}

/// What the Diagnostics screen shows about the watch link.
struct WatchLinkStatus: Sendable, Equatable {
    var lastHeartbeat: Date?
    var lastAck: WatchAck?
    var watchState: WatchState?
    var watchLastSeq: Int?
    var lastError: String?
}

/// The last failed `send` since the caller last looked. The publish closure is shared by `launch`,
/// `publish` and `receive`, and it swallows a failed send so a committed batch still reads as committed;
/// each caller takes the failure from here afterwards and reports it under its own op.
private final class SendFailure: Sendable {
    private let last = Mutex<String?>(nil)
    func set(_ error: String?) { last.withLock { $0 = error } }
    func take() -> String? { last.withLock { value in defer { value = nil }; return value } }
}

/// The pilot receiver (replaced in M04): commits each watch batch to the file queue through
/// `WatchBatchReceiver`, which publishes the whole context (heartbeat, zones, acknowledgement) only after
/// the commit, logs every transfer with whether it arrived while the app was not running, and persists
/// `currentInstallID` before each publish so a launch republish keeps working.
actor PilotWatchReceiver {
    private let receiver: WatchBatchReceiver
    private let diagnostics: any DiagnosticsLog
    private let now: @Sendable () -> Date
    private let classifier: @Sendable () async -> ArrivalState
    private let sendFailure: SendFailure
    private var status = WatchLinkStatus()

    /// `send` hands the context to WatchConnectivity; the install identifier is saved before it runs.
    init(
        sink: any PointSink, settings: @escaping @Sendable () async -> PhoneContextSettings,
        installIDs: any InstallIDStoring, diagnostics: any DiagnosticsLog,
        now: @escaping @Sendable () -> Date = { Date() },
        classifier: @escaping @Sendable () async -> ArrivalState,
        send: @escaping @Sendable (PhoneContext) async throws -> Void
    ) {
        let failure = SendFailure()
        receiver = WatchBatchReceiver(sink: sink, settings: settings, now: now) { context in
            if let id = context.ack?.installID { installIDs.save(id) }
            do {
                try await send(context)
            } catch {
                // The batch may already be committed: the failure is held for the caller, which logs it under
                // its own op, so the transfer line still reads committed:true. The next heartbeat or the
                // watch's repeat repairs it.
                failure.set("\(error)")
                return
            }
            failure.set(nil)
            diagnostics.record(DiagnosticsEvent(time: context.heartbeatAt, kind: .heartbeat, fields: [
                "direction": .string("sent"), "mode": .string(context.mode.rawValue),
                "stale_after_s": .int(context.staleAfterSeconds), "config_version": .int(context.configVersion),
                "zones": .int(context.zones.count), "acked_seq": .int(context.ack?.ackedSeq ?? 0)
            ]))
        }
        sendFailure = failure
        self.diagnostics = diagnostics
        self.now = now
        self.classifier = classifier
        self.installIDs = installIDs
    }

    private let installIDs: any InstallIDStoring

    func currentStatus() -> WatchLinkStatus { status }

    /// Every launch: republishes the stored acknowledgement of the persisted install.
    func launch() async {
        do {
            record(try await receiver.launch(installID: installIDs.load()), op: "launch")
        } catch {
            fail("\(error)", op: "launch")
        }
    }

    /// Heartbeat timer, or a settings change.
    func publish() async {
        do { record(try await receiver.publishContext(), op: "publish") } catch { fail("\(error)", op: "publish") }
    }

    /// One `transferUserInfo` body. Returns whether the batch is committed.
    @discardableResult
    func receive(payload: Data) async -> Bool {
        let state = await classifier()
        do {
            let batch = try WatchPayloadCodec.decodeBatch(payload)
            let receipt = try await receiver.receive(batch)
            diagnostics.record(DiagnosticsEvent(time: now(), kind: .transfer, fields: [
                "direction": .string("received"), "install_id": .string(batch.installID.uuidString),
                "seq": .int(batch.seq), "count": .int(batch.points.count),
                "committed": .bool(!receipt.repeatedBatch), "app_state": .string(state.rawValue),
                "timestamps": .string(batch.points.map { String(Int($0.timestamp.timeIntervalSince1970 * 1000)) }.joined(separator: ","))
            ]))
            status.lastAck = WatchAck(installID: batch.installID, ackedSeq: receipt.ackedSeq ?? 0)
            if let error = sendFailure.take() {
                fail(error, op: "receive_publish")
            } else {
                status.lastError = nil
            }
            return true
        } catch {
            diagnostics.record(DiagnosticsEvent(time: now(), kind: .transfer, fields: [
                "direction": .string("received"), "committed": .bool(false), "app_state": .string(state.rawValue),
                "error": .string("\(error)")
            ]))
            status.lastError = "\(error)"
            return false
        }
    }

    /// The watch's own application context.
    func receive(watchContext payload: Data) {
        do {
            let context = try WatchPayloadCodec.decodeWatchContext(payload)
            status.watchState = context.state
            status.watchLastSeq = context.lastSeq
            diagnostics.record(DiagnosticsEvent(time: now(), kind: .heartbeat, fields: [
                "direction": .string("watch_context"), "install_id": .string(context.installID.uuidString),
                "state": .string(context.state.rawValue), "last_seq": .int(context.lastSeq)
            ]))
        } catch {
            fail("\(error)", op: "watch_context")
        }
    }

    /// A context that reached WatchConnectivity becomes the last heartbeat; one whose send failed leaves the
    /// last heartbeat as it was and shows the failure instead.
    private func record(_ context: PhoneContext, op: String) {
        if let error = sendFailure.take() {
            fail(error, op: op)
            return
        }
        status.lastHeartbeat = context.heartbeatAt
        status.lastAck = context.ack
        status.lastError = nil
    }

    private func fail(_ error: String, op: String) {
        status.lastError = "\(op): \(error)"
        diagnostics.record(DiagnosticsEvent(time: now(), kind: .heartbeat, fields: [
            "direction": .string("sent"), "failed": .bool(true), "op": .string(op), "error": .string(error)
        ]))
    }
}
