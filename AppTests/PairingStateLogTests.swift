import Foundation
import Testing
import TrackexCore
import TrackexHubClient
@testable import Trackex

private final class EventLog: DiagnosticsLog, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [DiagnosticsEvent] = []
    func record(_ event: DiagnosticsEvent) { lock.lock(); stored.append(event); lock.unlock() }
    var events: [DiagnosticsEvent] { lock.lock(); defer { lock.unlock() }; return stored }
}

@Suite @MainActor struct PairingStateLogTests {
    @Test func writesOnePairingStateEventPerChangeAndNoneWhenUnchanged() async {
        let log = EventLog()
        let steps = Locked<[HubConnectionState]>([
            .unpaired, .unpaired, .paired(credential), .paired(credential), .rePairRequired(credential),
            .rePairRequired(credential), .unpaired
        ])
        let driven = ShellRouter(
            hub: ScriptedHub(state: .unpaired), defaults: freshDefaults(),
            connection: {
                var next = HubConnectionState.unpaired
                steps.mutate { next = $0.removeFirst() }
                return next
            }, log: log)
        for _ in 0..<7 { await driven.refresh() }
        let changes = log.events.map { event -> String in
            guard case let .string(state)? = event.fields["state"], case let .string(previous)? = event.fields["previous"],
                  case .string("pairing_state")? = event.fields["event"] else { return "other" }
            return "\(previous)>\(state)"
        }
        #expect(changes == ["unknown>unpaired", "unpaired>paired", "paired>re_pair_required", "re_pair_required>unpaired"])
        #expect(log.events.allSatisfy { $0.kind == .session })
        #expect(!String(describing: log.events).contains(credential.tlsPin))
    }
}
