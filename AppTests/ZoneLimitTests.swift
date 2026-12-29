import Foundation
import Testing
import TrackexCore
import TrackexStore
import TrackexWatchSync
@testable import Trackex

/// A phone keeps at most the zones one watch context carries: one more would stop every message to the watch.
@Suite @MainActor struct ZoneLimitTests {
    private func zone(_ index: Int) -> Zone {
        Zone(
            id: UUID(), name: "Z\(index)",
            circle: ZoneCircle(centre: Coordinate(latitude: 1, longitude: Double(index) / 10), radiusMetres: 100))
    }

    @Test func theStoreRefusesOneZoneTooManyButStillChangesTheOthers() async throws {
        let store = try PhoneStore.inMemory().zoneStore
        var last = zone(0)
        for index in 0..<ZoneLimitReached.maximum {
            last = zone(index)
            try await store.save(last)
        }
        let extra = zone(ZoneLimitReached.maximum)
        await #expect(throws: ZoneLimitReached.self) { try await store.save(extra) }
        last.name = "Renamed"
        try await store.save(last)
        #expect(try await store.zones().contains(last))
        // The most the store keeps is what a context still carries.
        let context = PhoneContext(
            heartbeatAt: Date(timeIntervalSince1970: 1_800_000_000), zones: try await store.zones().map(\.circle),
            staleAfterSeconds: 300, configVersion: 1, ack: nil)
        _ = try WatchPayloadCodec.encode(context)
    }

    @Test func theRestoringCardSaysWhenTheBackupDoesNotFit() {
        for count in [0, 3] {
            let words = ZoneRestoreText.card(backup: .overLimit, zoneCount: count)
            #expect(words.detail == ZoneRestoreText.overLimitDetail)
            #expect(!words.detail.contains("Waiting"))
        }
    }

    @Test func aContextThatStopsGoingOutIsLoggedOnceAndSoIsItsReturn() async {
        let log = KeptLog()
        let failures = ContextFailureLog(diagnostics: log)
        let context = PhoneContext(
            heartbeatAt: Date(timeIntervalSince1970: 1_800_000_000), zones: [], staleAfterSeconds: 300, configVersion: 1, ack: nil)
        await failures.attempt { context }
        await failures.attempt { throw HubError.unreachable }
        await failures.attempt { throw HubError.unreachable }
        await failures.attempt { context }
        #expect(log.events == ["watch_context_failed", "watch_context_restored"])
    }
}

private final class KeptLog: DiagnosticsLog, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String] = []

    var events: [String] { lock.withLock { kept } }

    func record(_ event: DiagnosticsEvent) {
        guard case let .string(name)? = event.fields["event"] else { return }
        lock.withLock { kept.append(name) }
    }
}
