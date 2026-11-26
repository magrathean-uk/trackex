import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient

private let pairReply = """
{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_000000000000000",\
"expires_at":"2026-07-16T10:00:00Z"}
"""

private func pairedClient() async throws -> (HubClient, TLSStub) {
    let certificate = try StubCertificate.hub.get()
    let stub = try await TLSStub(certificate: certificate) { request in
        request.path == "/v1/pair" ? .json(200, pairReply) : .json(200, #"{"deleted":0}"#)
    }
    let client = HubClient(secureStore: InMemorySecureItemStore(), requestTimeout: 5)
    let invitation = HubInvitation(hubURL: stub.url, tlsPin: certificate.pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE",
                                   expiresAt: Date(timeIntervalSinceNow: 600))
    _ = try await client.pair(invitation, deviceName: "G iPhone")
    return (client, stub)
}

/// What a history read's "the hub is slow, not unreachable" verdict rests on: only a connection made for
/// that read's own request, verified against the pin by the real transport, marks the read's probe.
@Suite("HubReach marks only the reading request's own verified connection")
struct HubReachTests {
    @Test func aRequestOfTheReadMarksItsProbeOnceTheTLSPinMatched() async throws {
        let (client, stub) = try await pairedClient()
        let reach = HubReach()
        let reachedBeforeReply = Mutex(false)
        stub.respond { _ in
            reachedBeforeReply.withLock { $0 = reach.hasReached }
            return .file(200, fixture("history/valid/tracks--zone-day-level3.json"))
        }

        _ = try await HubReach.$current.withValue(reach) {
            try await client.tracks(period: .all, level: 3, cursor: nil, ifNoneMatch: nil)
        }
        #expect(stub.requests.last?.path == "/v1/tracks")
        #expect(reachedBeforeReply.withLock { $0 })
    }

    @Test func anUploadThatVerifiedTheHubWhileTheReadStallsLeavesTheProbeUnmarked() async throws {
        let (client, stub) = try await pairedClient()
        let reach = HubReach()
        // The read: its probe is bound to its own task, which is still waiting for its first reply.
        let (stalled, release) = AsyncStream<Void>.makeStream()
        let read = Task { await HubReach.$current.withValue(reach) { for await _ in stalled {} } }
        // The upload runs outside the read, through the same transport, and gets a verified answer.
        let before = stub.requests.count
        _ = try await client.deleteDay(LocalDay(year: 2026, month: 6, day: 14)!)
        #expect(stub.requests.count == before + 1)
        #expect(!reach.hasReached)
        release.finish()
        await read.value
    }
}
