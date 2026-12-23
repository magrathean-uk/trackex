import Foundation
import Security
import TrackexCore

extension BackgroundBatchUploader {
    // MARK: Outcome

    /// The outcome and, for anything but an acknowledgement or a refusal, a short reason for the
    /// diagnostics line. `pinned` is the task's own proof (see the type's notes).
    func outcome(of task: URLSessionTask, error: Error?, body: Data, pinned: Bool)
        -> (BackgroundUploadOutcome, String?) {
        guard let http = task.response as? HTTPURLResponse else { return (.lost, error == nil ? "no_response" : "transport") }
        // The connection failed after the headers: a refusal-class status is counted like a complete one
        // without pin proof (its body cannot be trusted), anything else backs off.
        guard error == nil else {
            let outcome = Self.unpinnedOutcome(status: http.statusCode)
            return outcome == .unverifiedRefusal ? (outcome, "transport_after_refusal") : (.failed, "transport")
        }
        guard pinned else {
            return (Self.unpinnedOutcome(status: http.statusCode), "unpinned")
        }
        switch http.statusCode {
        case 200..<300:
            return (try? HubWire.ingestOK(body)) != nil ? (.acknowledged, nil) : (.failed, "bad_body")
        case 401:
            if markRePairRequired(sentWith: task.originalRequest?.value(forHTTPHeaderField: "Authorization")) {
                diagnostics.log?.record(DiagnosticsEvent(kind: .session, fields: [
                    "event": .string("re_pair_required"), "endpoint": .string("ingest"), "status": .int(401)
                ]))
            }
            return (.failed, "unauthorized")
        case let status where OutboxBackoff.retryableStatuses.contains(status):
            return (.failed, "busy")
        case 400..<500:
            return (.rejected(code: (try? HubWire.errorEnvelope(body))?.code ?? "unknown"), nil)
        default:
            return (.failed, "server")
        }
    }

    /// As `HubClient` does: only the bearer that was refused; a pairing that replaced it stays valid,
    /// also when it is written between this read and the write.
    /// True when the flag was written by this call (once per transition).
    private func markRePairRequired(sentWith authorization: String?) -> Bool {
        guard let current = try? credentials.load(), let authorization, !current.rePairRequired,
              current.authorising(URLRequest(url: current.hubURL)).value(forHTTPHeaderField: "Authorization") == authorization
        else { return false }
        return (try? credentials.update(ifStill: current) { stored in
            var stored = stored
            stored.rePairRequired = true
            return stored
        }) ?? false
    }

    /// Whether the certificate is the pinned one, kept with the pairing as `HubClient` keeps it, so a screen that
    /// reads the pairing knows of a mismatch no request of the app itself has met.
    func pinMatches(_ leaf: SecCertificate, of stored: HubDeviceCredential) -> Bool {
        let matches = HubTransport.fingerprint(leaf) == stored.tlsPin
        if stored.certificateChanged == matches {
            _ = try? credentials.update(ifStill: stored) { current in
                var current = current
                current.certificateChanged = !matches
                return current
            }
        }
        return matches
    }

    /// A task's `operation|file|start` description, the start in seconds since 1970.
    struct TaskTag {
        let operation: Int64
        let file: String
        let started: Date?
    }

    static func parse(_ description: String?) -> TaskTag? {
        guard let parts = description?.split(separator: "|"), parts.count >= 2,
              let operation = Int64(parts[0]) else { return nil }
        let started = parts.count >= 3 ? Double(parts[2]).map { Date(timeIntervalSince1970: $0) } : nil
        return TaskTag(operation: operation, file: String(parts[1]), started: started)
    }
}

extension BackgroundBatchUploader {
    /// A reply without the task's own pin proof is never trusted: no acknowledgement, re-pair or
    /// quarantine comes from it by itself. A 2xx is sent again in process; a refusal-class 4xx is counted.
    static func unpinnedOutcome(status: Int) -> BackgroundUploadOutcome {
        switch status {
        case 200..<300:
            return .unverified
        case 400..<500 where status != 401 && !OutboxBackoff.retryableStatuses.contains(status):
            return .unverifiedRefusal
        default:
            return .failed
        }
    }
}
