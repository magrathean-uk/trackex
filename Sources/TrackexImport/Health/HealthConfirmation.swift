import Foundation

/// Whether the owner has confirmed Health importing. Until then nothing imports Health on its own (launch,
/// background delivery), so a preview cancelled at onboarding leaves nothing behind. The confirmation is
/// recorded when the confirmed preview's run starts, never before.
public struct HealthConfirmation: @unchecked Sendable {
    public static let confirmedKey = "import.health.confirmed"
    /// Set on the first launch with import previews, once the upgrade below has been settled.
    static let settledKey = "import.health.confirmation-settled"

    let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var isConfirmed: Bool { defaults.bool(forKey: Self.confirmedKey) }

    public func confirm() { defaults.set(true, forKey: Self.confirmedKey) }

    /// Called at every launch before anything reads `isConfirmed`; acts once per install. An install from
    /// before import previews that had asked for Health access (the old app registered background delivery
    /// then, on every launch) or had imported Health counts as confirmed, so an upgrade never loses
    /// background delivery, even when its first import never finished. A new install starts unconfirmed.
    public func settleUpgrade(askedBefore: Bool, importedBefore: Bool) {
        guard !defaults.bool(forKey: Self.settledKey) else { return }
        if askedBefore || importedBefore { confirm() }
        defaults.set(true, forKey: Self.settledKey)
    }
}
