import Foundation
import TrackexCore

extension ZoneBackup {
    public enum Backup: Sendable, Hashable {
        /// Not checked yet.
        case unknown
        /// Nothing to keep: no zone record on this phone and none in the item.
        case empty
        /// The item holds everything this phone has.
        case saved
        /// The last write or read failed; tried again on the next foreground, timer or edit.
        case notSaved(reason: String)
        /// The item exists but cannot be read. Its bytes are preserved.
        case unreadable

        /// The zones here and in the item are too many together; both are left as they are.
        public static let overLimit = Backup.notSaved(
            reason: "this phone and the backup hold more than \(ZoneLimitReached.maximum) zones together")
    }

    /// Why a merge was refused (`Backup.overLimit`).
    public struct Refusal: Sendable, Hashable {
        /// Active zones in the union beyond the limit.
        public var excess: Int
        /// False when the zones that are only in the item pass the limit by themselves, so removing every zone on
        /// this phone would not let the merge through.
        public var fixableHere: Bool

        public init(excess: Int, fixableHere: Bool) {
            self.excess = excess
            self.fixableHere = fixableHere
        }
    }

    public struct Status: Sendable, Hashable {
        public var backup: Backup
        public var settled: Bool
        /// Live zones on this phone, inactive ones included.
        public var zoneCount: Int
        /// Live zones kept but not applied: centred beyond `ZoneCircle.maxZoneCentreLatitude` (restored from a
        /// backup made before the limit). Shown in Diagnostics.
        public var inactiveZoneCount = 0
        /// Set from a merge refused for the zone limit until a later merge has been applied.
        public var refusal: Refusal?
    }

    /// Posted when `Status.refusal` changes, on the backup's own queue; the object is the backup.
    public static let refusalDidChange = Notification.Name("eu.bolyki.trackex.zone-backup.refusal")

    /// Whether the item brings this phone something: a record it lacks or that wins over its own, or an item
    /// kept empty on purpose. The item holding only this phone's own edits is not an adoption.
    static func adopts(_ remote: ZoneSnapshot, union: ZoneSnapshot, local: ZoneSnapshot) -> Bool {
        remote.isEmpty || union != local
    }

    /// Whether taking the union would give either side more zones than the limit. When both sides already hold
    /// exactly the union (a list stored before the limit was enforced), there is nothing to refuse.
    static func isOverLimit(_ union: ZoneSnapshot, of local: ZoneSnapshot, _ remote: ZoneSnapshot) -> Bool {
        union.activeZoneCount > ZoneLimitReached.maximum && (union != local || union != remote)
    }
}
