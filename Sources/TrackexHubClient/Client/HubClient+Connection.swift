import Foundation
import TrackexCore

/// What every bearer request reports about the pairing: whether the hub still shows the pinned certificate, and
/// whether a refused bearer has a successor.
extension HubClient {
    /// Sends a body that is already encoded, so that a managed upload puts on the wire the very bytes its attempt's
    /// digest was taken from. Every admission check of a bearer request still applies (`authorised`).
    func ingest(_ upload: PreparedUpload) async throws {
        let path = upload.carriesWatchPrivacyGaps ? "/v1/ingest/watch-gaps" : "/v1/ingest/overland"
        let response: HubTransportResponse
        do {
            response = try await authorised(HubRequest(method: "POST", path: path, body: upload.body)).1
        } catch HubError.rejected(status: 404, code: "not_found", message: _) where upload.carriesWatchPrivacyGaps {
            // A Hub without gap support must leave this upload queued with its original boundary.
            throw HubError.server(status: 503, code: "watch_privacy_gap_unavailable")
        }
        if let managed = response.managedMutation {
            guard managed.result == "ok", managed.received == upload.featureCount else { throw HubError.malformedReply }
            return
        }
        try decode { try HubWire.ingestOK(response.body) }
    }

    /// A tick now and after each change of `connectionState()` that a request made, so a screen that shows the
    /// pairing reads it again.
    public nonisolated func connectionChanges() -> AsyncStream<Void> { connectionSignals.subscribe() }

    /// Sends a bearer request and keeps whether the paired hub's own certificate answered it. Any reply counts,
    /// also a refusal; a hub that cannot be reached says nothing about its certificate.
    func sendNotingCertificate(_ request: HubRequest, from stored: HubDeviceCredential) async throws -> HubTransportResponse {
        let response: HubTransportResponse
        do {
            response = try await send(request, to: stored.hubURL, pin: stored.tlsPin, bearer: stored)
        } catch HubError.pinMismatch {
            noteCertificate(changed: true, for: stored)
            throw HubError.pinMismatch
        }
        noteCertificate(changed: false, for: stored)
        return response
    }

    private func noteCertificate(changed: Bool, for stored: HubDeviceCredential) {
        // The last record read, not `stored`: another request may have written the flag while this one was out.
        if case let known?? = lastKnown, known.certificateChanged == changed { return }
        let written = try? persist(ifStill: stored) { current in
            var current = current
            current.certificateChanged = changed
            return current
        }
        if written == true { connectionSignals.send() }
    }

    /// After a 401: true when a successor was stored and the request can be sent again. Otherwise the pairing is marked
    /// as needing a re-pair and this is false.
    func renewedAfterRefusal(of request: HubRequest, from stored: HubDeviceCredential, renewing: Bool) async throws -> Bool {
        if renewing, request.path != HubRequest.rotation.path, try await renew(stored) { return true }
        if try markRePairRequired(bearerOf: stored) {
            record("re_pair_required", ["endpoint": .string(request.diagnosticEndpointName), "status": .int(401)])
        }
        return false
    }

    /// True when the flag was written: the pairing that was refused, still stored and not flagged yet.
    private func markRePairRequired(bearerOf used: HubDeviceCredential) throws -> Bool {
        // Only the pairing that was refused: one that replaced it meanwhile stays valid.
        let written = try persist(ifStill: used) { current in
            var current = current
            current.rePairRequired = true
            return current
        }
        if written { connectionSignals.send() }
        return written
    }

    /// The hub refused `stored`. When the reply to an earlier rotation was lost, the hub already issued a successor
    /// and takes the bearer it replaced only for that rotation, so it is asked once more before the pairing counts as
    /// expired. True when the successor is stored; false when the rotation was refused too, or the pairing changed
    /// meanwhile. Any other failure is thrown, since it leaves open whether there is a successor.
    func renew(_ stored: HubDeviceCredential) async throws -> Bool {
        guard let current = try credential(), current.isSamePairing(as: stored) else { return false }
        let response = try await send(.rotation, to: stored.hubURL, pin: stored.tlsPin, bearer: stored)
        guard response.status != 401 else { return false }
        guard (200..<300).contains(response.status) else { throw failure(response, bearerRoute: true) }
        do {
            _ = try storeRotation(response, of: stored)
        } catch HubError.notPaired {
            return false
        }
        record("bearer_renewed_after_refusal")
        connectionSignals.send()
        return true
    }

    /// The background uploader writes the re-pair flag itself after a 401, before anything asked for a successor. A
    /// renewal without an answer takes the flag back, so the next request asks again as every other one does.
    func renewFlaggedPairing() async {
        guard let stored = try? credential(), stored.rePairRequired else { return }
        do {
            _ = try await renew(stored)
        } catch {
            let written = try? persist(ifStill: stored) { current in
                var current = current
                current.rePairRequired = false
                return current
            }
            if written == true { connectionSignals.send() }
        }
    }
}
