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

/// Holds a revoke until released, also one that arrives after the release. Cancellation does not free it.
private actor RevokeGate {
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func release() {
        released = true
        waiting?.resume()
        waiting = nil
    }
}

/// "Unpair" asks the hub to revoke first, for a short time, and removes the pairing from the phone in any case.
@Suite @MainActor struct UnpairTests {
    private struct Refused: Error {}

    @Test func revokesThenForgets() async {
        let steps = Locked<[String]>([])
        let note = await AppModel.unpair(
            revoke: { steps.mutate { $0.append("revoke") } },
            forget: { steps.mutate { $0.append("forget") }; return nil })
        #expect(note == nil && steps.value == ["revoke", "forget"])
    }

    @Test func aHubThatRefusesIsForgottenAnywayWithANote() async {
        let forgotten = Locked(0)
        let note = await AppModel.unpair(
            revoke: { throw Refused() },
            forget: { forgotten.mutate { $0 += 1 }; return nil })
        #expect(note == AppModel.hubNotTold && forgotten.value == 1)
    }

    /// The revoke does not return, cancelled or not, until the test releases it: the phone forgets before that.
    @Test func aHubThatNeverAnswersIsForgottenBeforeTheRevokeReturns() async {
        let forgotten = Locked(0)
        let gate = RevokeGate()
        let unpairing = Task {
            await AppModel.unpair(
                within: .milliseconds(20),
                revoke: {
                    await gate.wait()
                    throw Refused()
                },
                forget: { forgotten.mutate { $0 += 1 }; return nil })
        }
        // Ten seconds of wall time at most, so that a missing limit fails here instead of hanging.
        let deadline = Date().addingTimeInterval(10)
        while forgotten.value == 0, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(forgotten.value == 1, "the pairing was not removed while the revoke was still out")
        await gate.release()
        let note = await unpairing.value
        #expect(note == AppModel.hubNotTold && forgotten.value == 1)
    }

    @Test func aPairingThatCouldNotBeRemovedIsWhatIsReported() async {
        let note = await AppModel.unpair(revoke: { throw Refused() }, forget: { "not removed" })
        #expect(note == "not removed")
    }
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
