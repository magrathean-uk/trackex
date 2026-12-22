import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

private let tilePairReply = """
{"device_id":"0b8f7d52-6a3c-4e19-b7d4-2c5e8f1a9b30","token":"trkx_fixturetokenNOTREAL_000000000000000",\
"expires_at":"2026-07-16T10:00:00Z"}
"""

@Suite("HubClient route tiles (v1.1)")
struct HubClientTileTests {
    @Test func aTileIsFetchedWithTheBearerAndRevalidatedWithItsETag() async throws {
        let certificate = try StubCertificate.hub.get()
        let payload = Data([1, 0, 0, 0, 0, 0, 0, 0])
        let stub = try await TLSStub(certificate: certificate) { request in
            if request.path == "/v1/pair" { return .json(200, tilePairReply) }
            if request.header("If-None-Match") == "\"t1\"" { return StubResponse(status: 304, body: Data()) }
            if request.target.hasPrefix("/v1/tiles/13/4101/") {
                // A partial tile: the hub is still warming a day.
                return StubResponse(status: 200, body: payload, headers: ["Cache-Control": "no-store"])
            }
            if request.target.hasPrefix("/v1/tiles/13/4102/") {
                return StubResponse(status: 200, body: payload, headers: ["ETag": "\"t2\"", "Cache-Control": "no-store"])
            }
            return StubResponse(status: 200, body: payload, headers: ["ETag": "\"t1\""])
        }
        let client = HubClient(secureStore: InMemorySecureItemStore(), requestTimeout: 5)
        _ = try await client.pair(
            HubInvitation(hubURL: stub.url, tlsPin: certificate.pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE",
                          expiresAt: Date(timeIntervalSinceNow: 600)),
            deviceName: "G iPhone")
        let key = try #require(RouteTileKey(z: 13, x: 4_100, y: 2_730))

        #expect(try await client.tile(key, ifNoneMatch: nil) == .fresh(payload, etag: "\"t1\""))
        let request = try #require(stub.requests.last)
        #expect(request.method == "GET")
        #expect(request.target == "/v1/tiles/13/4100/2730?v=2")
        #expect(request.header("Authorization")?.hasPrefix("Bearer ") == true)

        #expect(try await client.tile(key, ifNoneMatch: "\"t1\"") == .notModified)

        // Untagged, or tagged but no-store: never a final tag.
        let partial = try #require(RouteTileKey(z: 13, x: 4_101, y: 2_730))
        #expect(try await client.tile(partial, ifNoneMatch: nil) == .fresh(payload, etag: nil))
        let noStore = try #require(RouteTileKey(z: 13, x: 4_102, y: 2_730))
        #expect(try await client.tile(noStore, ifNoneMatch: nil) == .fresh(payload, etag: nil))
    }

    @Test func aTileBodyPastTheLimitIsRefusedWhileItArrives() async throws {
        let certificate = try StubCertificate.hub.get()
        let huge = Data(repeating: 0, count: RouteTilePayload.maxPayloadBytes + 1)
        let stub = try await TLSStub(certificate: certificate) { request in
            if request.path == "/v1/pair" { return .json(200, tilePairReply) }
            return StubResponse(status: 200, body: huge, headers: ["ETag": "\"big\""])
        }
        let client = HubClient(secureStore: InMemorySecureItemStore(), requestTimeout: 5)
        _ = try await client.pair(
            HubInvitation(hubURL: stub.url, tlsPin: certificate.pin, code: "Q2hhbmdlTWVJbkFUZXN0MDE",
                          expiresAt: Date(timeIntervalSinceNow: 600)),
            deviceName: "G iPhone")
        let key = try #require(RouteTileKey(z: 13, x: 4_100, y: 2_730))
        await #expect(throws: HubError.malformedReply) { try await client.tile(key, ifNoneMatch: nil) }
    }

    /// No `Content-Length`, so only the streaming limit can stop it: the early length check never sees a number.
    @Test func aBodyOfUnannouncedLengthIsStoppedAtTheLimitAsItArrives() async throws {
        let certificate = try StubCertificate.hub.get()
        let stub = try await TLSStub(certificate: certificate) { request in
            var response = StubResponse(status: 200, body: Data(repeating: 7, count: request.path == "/big" ? 20_000 : 500))
            response.announcesLength = false
            return response
        }
        let transport = HubTransport(tlsPin: certificate.pin, requestTimeout: 5)
        func request(_ path: String) -> URLRequest { URLRequest(url: stub.url.appendingPathComponent(path)) }
        let small = try await transport.send(request("small"), maxBodyBytes: 1_000)
        #expect(small.body.count == 500)
        await #expect(throws: HubError.malformedReply) { try await transport.send(request("big"), maxBodyBytes: 1_000) }
    }

    @Test func aBodyCollectorKeepsAtMostItsLimit() throws {
        #expect(throws: HubError.malformedReply) { try BodyCollector(limit: 3, expected: 4) }
        var collector = try BodyCollector(limit: 3, expected: -1)
        for byte: UInt8 in [1, 2, 3] { try collector.append(byte) }
        #expect(throws: HubError.malformedReply) { try collector.append(4) }
        #expect(collector.data == Data([1, 2, 3]))
    }
}
