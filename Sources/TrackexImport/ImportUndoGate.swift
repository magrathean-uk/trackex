import Foundation

/// Whether an import may start against the paired hub (#217): every import can be undone, which needs the hub's
/// `POST /v1/points/delete-keys`, and a hub from before import undo stores imported points without the run that would
/// let it remove them later. Upgrading such a hub afterwards cannot bring that back, so the import is refused up front.
/// A hub that passed the check once is remembered by its certificate pin, so imports also start while it is
/// unreachable; one never checked cannot be vouched for then.
public final class ImportUndoGate: @unchecked Sendable {
    public enum Verdict: Sendable, Hashable {
        case allowed
        /// The hub answered that it has no import undo.
        case hubTooOld
        /// The hub could not be asked, and has not passed the check before.
        case unchecked

        /// The line the import screen shows; nil when the import may start.
        public var message: String? {
            switch self {
            case .allowed: nil
            case .hubTooOld: "Update the hub before importing. This hub cannot undo an import."
            case .unchecked: "Could not check the hub supports undo. Try again when it is reachable."
            }
        }
    }

    static let checkedPinKey = "import.undo.checked-pin"

    private let defaults: UserDefaults
    private let pin: @Sendable () async -> String?
    private let probe: @Sendable () async throws -> Bool

    /// - Parameters:
    ///   - pin: the paired hub's certificate pin; nil while unpaired, when nothing is uploaded to vouch for.
    ///   - probe: asks the paired hub whether it has import undo; throws when it cannot be asked.
    public init(
        defaults: UserDefaults, pin: @escaping @Sendable () async -> String?,
        probe: @escaping @Sendable () async throws -> Bool
    ) {
        self.defaults = defaults
        self.pin = pin
        self.probe = probe
    }

    public func check() async -> Verdict {
        guard let pin = await pin() else { return .allowed }
        if defaults.string(forKey: Self.checkedPinKey) == pin { return .allowed }
        do {
            guard try await probe() else { return .hubTooOld }
        } catch {
            return .unchecked
        }
        // The probe went to whichever hub was paired when it ran: vouch only if that is still the one read before it.
        guard await self.pin() == pin else { return .unchecked }
        defaults.set(pin, forKey: Self.checkedPinKey)
        return .allowed
    }
}
