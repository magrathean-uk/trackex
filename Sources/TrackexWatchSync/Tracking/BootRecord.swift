import Foundation

/// The boot the app runs in. `kern.boottime` moves by a few seconds when the clock is corrected, so a boot
/// time within `toleranceSeconds` of the stored one is the same boot and keeps its identifier.
public struct BootRecord: Codable, Hashable, Sendable {
    public var id: String
    public var bootTime: TimeInterval

    public static let toleranceSeconds: TimeInterval = 120

    public init(id: String, bootTime: TimeInterval) {
        self.id = id
        self.bootTime = bootTime
    }

    /// The record for this launch and whether the watch restarted since `stored` (false at first launch).
    public static func resolve(stored: BootRecord?, bootTime: TimeInterval) -> (record: BootRecord, restarted: Bool) {
        if let stored, abs(stored.bootTime - bootTime) <= toleranceSeconds { return (stored, false) }
        return (BootRecord(id: String(Int(bootTime.rounded())), bootTime: bootTime), stored != nil)
    }
}
