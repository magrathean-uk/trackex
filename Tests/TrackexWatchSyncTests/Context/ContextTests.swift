import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

private actor Sent {
    var contexts: [PhoneContext] = []
    var failNext = false
    func record(_ c: PhoneContext) throws {
        if failNext { failNext = false; throw ScriptedFailure() }
        contexts.append(c)
    }
    func setFail() { failNext = true }
}

private func circle(_ lat: Double, _ lon: Double, _ r: Double = 100) -> ZoneCircle {
    ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: r)
}

private func makePublisher(_ sent: Sent, zones: [ZoneCircle] = []) -> PhoneContextPublisher {
    PhoneContextPublisher(zones: zones, send: { try await sent.record($0) })
}

private let install = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

@Suite struct ContextTests {
    @Test func roundTripCarriesEveryZoneAndTheLatestAckTogether() async throws {
        let sent = Sent()
        let zones = [circle(50, 10), circle(51, 11, 250), circle(52, 12, 5000)]
        let p = makePublisher(sent)
        _ = try await p.launch(zones: zones)
        _ = try await p.setAck(WatchAck(installID: install, ackedSeq: 2))
        _ = try await p.setAck(WatchAck(installID: install, ackedSeq: 5))
        let last = try #require(await sent.contexts.last)
        let received = try WatchPayloadCodec.decodePhoneContext(WatchPayloadCodec.encode(last))
        #expect(received.zones == zones)
        #expect(received.ack == WatchAck(installID: install, ackedSeq: 5))
    }

    @Test func zoneEditAfterAckKeepsTheAck() async throws {
        let sent = Sent()
        let p = makePublisher(sent, zones: [circle(50, 10)])
        _ = try await p.setAck(WatchAck(installID: install, ackedSeq: 3))
        let before = try #require(await sent.contexts.last).configVersion
        _ = try await p.setZones([circle(50, 10), circle(51, 11)])
        let last = try #require(await sent.contexts.last)
        #expect(last.ack?.ackedSeq == 3)
        #expect(last.zones.count == 2)
        #expect(last.configVersion == before + 1)
        _ = try await p.setStaleAfter(seconds: 120)
        let after = try #require(await sent.contexts.last)
        #expect(after.staleAfterSeconds == 120 && after.ack?.ackedSeq == 3 && after.zones.count == 2)
    }

    @Test func ackNeverMovesBackAndLaunchRepublishesEverything() async throws {
        let sent = Sent()
        let p = makePublisher(sent, zones: [circle(50, 10)])
        _ = try await p.setAck(WatchAck(installID: install, ackedSeq: 4))
        _ = try await p.setAck(WatchAck(installID: install, ackedSeq: 2))
        #expect(try #require(await sent.contexts.last).ack?.ackedSeq == 4)
        _ = try await p.launch()
        let launched = try #require(await sent.contexts.last)
        #expect(launched.ack?.ackedSeq == 4 && launched.zones.count == 1)
    }

    @Test func failedPublishKeepsStateAndRetryCarriesIt() async throws {
        let sent = Sent()
        let p = makePublisher(sent)
        _ = try await p.setAck(WatchAck(installID: install, ackedSeq: 1))
        await sent.setFail()
        await #expect(throws: ScriptedFailure.self) { _ = try await p.setZones([circle(50, 10)]) }
        let retried = try await p.publish()
        #expect(retried.zones.count == 1 && retried.ack?.ackedSeq == 1)
    }
}

@Suite struct ZonesUnknownTests {
    @Test func nothingIsPublishedBeforeTheZonesWereSetOnce() async throws {
        let sent = Sent()
        let p = PhoneContextPublisher(send: { try await sent.record($0) })
        await #expect(throws: PhoneContextPublisher.ZonesUnknown.self) { try await p.publish() }
        await #expect(throws: PhoneContextPublisher.ZonesUnknown.self) {
            try await p.setAck(WatchAck(installID: install, ackedSeq: 4))
        }
        await #expect(throws: PhoneContextPublisher.ZonesUnknown.self) { try await p.launch(zones: nil) }
        #expect(await sent.contexts.isEmpty)
        // The held ack goes out with the first publish after a successful zone read.
        let context = try await p.launch(zones: [])
        #expect(context.zones.isEmpty && context.ack?.ackedSeq == 4)
        #expect(await sent.contexts.count == 1)
    }

    @Test func zonesGivenAtInitCountAsKnown() async throws {
        let sent = Sent()
        let p = makePublisher(sent, zones: [])
        _ = try await p.publish()
        #expect(await sent.contexts.count == 1)
    }
}
