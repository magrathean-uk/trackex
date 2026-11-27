import Foundation
import Synchronization
import Testing
@testable import TrackexImport

/// #217: an import starts only when the paired hub can undo it.
@Suite struct ImportUndoGateTests {
    private final class Hub: Sendable {
        let pin = Mutex<String?>("a1")
        let answer = Mutex<Result<Bool, any Error>>(.success(true))
        let probes = Mutex(0)

        func gate(_ defaults: UserDefaults) -> ImportUndoGate {
            ImportUndoGate(defaults: defaults, pin: { self.pin.withLock { $0 } }, probe: {
                self.probes.withLock { $0 += 1 }
                return try self.answer.withLock { $0 }.get()
            })
        }
    }

    private struct Unreachable: Error {}

    private func defaults() throws -> UserDefaults {
        let name = "import-undo-gate-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func anOlderHubIsRefusedWithOnePlainLine() async throws {
        let hub = Hub()
        hub.answer.withLock { $0 = .success(false) }
        let verdict = await hub.gate(try defaults()).check()
        #expect(verdict == .hubTooOld)
        #expect(verdict.message == "Update the hub before importing. This hub cannot undo an import.")
    }

    @Test func aCurrentHubIsAskedOnceAndThenTrustedOffline() async throws {
        let hub = Hub()
        let store = try defaults()
        #expect(await hub.gate(store).check() == .allowed)
        hub.answer.withLock { $0 = .failure(Unreachable()) }
        #expect(await hub.gate(store).check() == .allowed)
        #expect(hub.probes.withLock { $0 } == 1)
    }

    @Test func aHubNeverCheckedCannotBeVouchedForWhileUnreachable() async throws {
        let hub = Hub()
        hub.answer.withLock { $0 = .failure(Unreachable()) }
        #expect(await hub.gate(try defaults()).check() == .unchecked)
    }

    /// A probe answered while the pairing moved to another hub vouches for neither.
    @Test func aPairingChangedDuringTheProbeIsNotVouchedFor() async throws {
        let hub = Hub()
        let store = try defaults()
        let gate = ImportUndoGate(defaults: store, pin: { hub.pin.withLock { $0 } }, probe: {
            hub.pin.withLock { $0 = "b2" }
            return true
        })
        #expect(await gate.check() == .unchecked)
        #expect(await hub.gate(store).check() == .allowed)
        #expect(hub.probes.withLock { $0 } == 1, "b2 itself was asked again")
    }

    @Test func anotherHubIsCheckedAgain() async throws {
        let hub = Hub()
        let store = try defaults()
        #expect(await hub.gate(store).check() == .allowed)
        hub.pin.withLock { $0 = "b2" }
        hub.answer.withLock { $0 = .success(false) }
        #expect(await hub.gate(store).check() == .hubTooOld)
        #expect(hub.probes.withLock { $0 } == 2)
    }

    /// Review round 2, blocker 8: an import made while unpaired could later go to an older hub, so none starts.
    @Test func anUnpairedPhoneStartsNoImport() async throws {
        let hub = Hub()
        hub.pin.withLock { $0 = nil }
        let verdict = await hub.gate(try defaults()).check()
        #expect(verdict == .notPaired)
        #expect(verdict.message == "Pair your hub first.")
        #expect(hub.probes.withLock { $0 } == 0)
    }
}
