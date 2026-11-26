import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient

final class TransferLog: DiagnosticsLog {
    private let storage = Mutex<[DiagnosticsEvent]>([])
    func record(_ event: DiagnosticsEvent) { storage.withLock { $0.append(event) } }
    var events: [DiagnosticsEvent] { storage.withLock { $0 } }
    var names: [String] {
        events.compactMap { if case .string(let name) = $0.fields["event"] { name } else { nil } }
    }
}

@Suite("Outbox transfer diagnostics")
struct OutboxDiagnosticsTests {
    @Test func successRecordsLifecycleWithoutPointOrCredentialFields() async throws {
        let log = TransferLog()
        let rig = try OutboxRig(diagnostics: log)
        try await rig.commit(outboxTrack(from: 0, count: 2))
        await rig.outbox.flush()
        #expect(log.names == ["flush_requested", "batch_formed", "upload_task_created", "task_completed", "acknowledged"])
        #expect(log.events.allSatisfy { $0.kind == .transfer })
        #expect(log.events[1].fields["point_count"] == .int(2))
        #expect(log.events[3].fields["http_status"] == .int(200))
        let allowed: Set<String> = ["event", "operation_id", "trigger", "pending_points", "backoff_remaining",
                                    "point_count", "session", "http_status", "duration"]
        #expect(log.events.allSatisfy { Set($0.fields.keys).isSubset(of: allowed) })
    }

    @Test func unreachableBacksOffAndRelaunchRetries() async throws {
        let log = TransferLog()
        let rig = try OutboxRig(diagnostics: log)
        await rig.hub.script(.fail(.unreachable))
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.outbox.flush()
        #expect(!log.names.contains("acknowledged"))
        #expect(log.names.last == "backoff_scheduled")
        #expect(log.events.last?.fields["seconds"] == .double(5))
        let failure = try #require(log.events.first { $0.fields["error_domain"] != nil })
        #expect(failure.fields["path_status"] != nil)
        #expect(failure.fields["interface"] != nil)
        #expect(failure.fields["vpn_hint"] != nil)
        print("negative case: unreachable hub failed; backoff_scheduled seconds=5; no acknowledgement")
        await rig.outbox.flush()
        #expect(log.events.last?.fields["backoff_remaining"] == .double(5))
        #expect(await rig.hub.ingestCalls == 1)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(log.names.last == "acknowledged")
        #expect(await rig.hub.ingestCalls == 2)
    }

    @Test func anUnreachableUploadLogsTheTransportErrorNotTheHubErrorAndNoAddress() async throws {
        let log = TransferLog()
        let rig = try OutboxRig(diagnostics: log)
        let failingURL = URL(string: "https://10.9.8.7:8443/v1/ingest/overland")!
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 50)
        await rig.hub.script(.unreachableBecause(URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorFailingURLErrorKey: failingURL, NSUnderlyingErrorKey: posix
        ])))
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.outbox.flush()
        let completed = try #require(log.events.first { $0.fields["event"] == .string("task_completed") })
        #expect(completed.fields["error_domain"] == .string(NSURLErrorDomain))
        #expect(completed.fields["error_code"] == .int(URLError.notConnectedToInternet.rawValue))
        #expect(completed.fields["underlying_error_domain"] == .string(NSPOSIXErrorDomain))
        #expect(completed.fields["underlying_error_code"] == .int(50))
        #expect(!String(describing: log.events).contains("10.9.8.7"))
    }

    @Test func rejectionQuarantinesWithoutRetryOrLeakingServerText() async throws {
        let log = TransferLog()
        let rig = try OutboxRig(diagnostics: log)
        await rig.hub.script(.fail(.rejected(status: 422, code: "secret-code", message: "secret-message")))
        try await rig.commit(outboxTrack(from: 0, count: 1))
        await rig.outbox.flush()
        #expect(log.names.last == "quarantined")
        #expect(!log.names.contains("backoff_scheduled"))
        print("negative case: rejected batch failed HTTP 422; quarantined; no retry")
        #expect(!String(describing: log.events).contains("secret-"))
        #expect(log.events.first { $0.fields["http_status"] == .int(422) } != nil)
        await rig.outbox.flush(trigger: .relaunch)
        #expect(await rig.hub.ingestCalls == 1)
    }
}
