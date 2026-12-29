import Foundation

/// The per-zone merge (DEC-061): union by id, and for one id the higher version wins; on equal versions the
/// later modified time, then the deletion. Commutative, associative and idempotent, so the order in which two
/// phones and a Keychain sync meet does not matter: every side converges on its next read, merge and write.
/// The merge never drops a record to fit the zone limit; the caller refuses a union with too many zones.
public enum ZoneSnapshotMerge {
    public static func merge(_ a: ZoneSnapshot, _ b: ZoneSnapshot) -> ZoneSnapshot {
        ZoneSnapshot(unioned: union(a.records, b.records))
    }

    /// Whether `a` wins over `b` for the same id. A full tie with different contents (two phones writing in the
    /// same millisecond at the same version) falls back to a fixed order of the contents, so both sides agree.
    public static func wins(_ a: ZoneRecord, over b: ZoneRecord) -> Bool {
        if a.version != b.version { return a.version > b.version }
        if a.modifiedMs != b.modifiedMs { return a.modifiedMs > b.modifiedMs }
        if a.deleted != b.deleted { return a.deleted }
        return tieKey(a) > tieKey(b)
    }

    static func union(_ a: [ZoneRecord], _ b: [ZoneRecord]) -> [ZoneRecord] {
        var byID: [UUID: ZoneRecord] = [:]
        for record in a + b {
            if let kept = byID[record.id], !wins(record, over: kept) { continue }
            byID[record.id] = record
        }
        return byID.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private static func tieKey(_ r: ZoneRecord) -> String {
        "\(r.name ?? "")|\(r.lat ?? 0)|\(r.lon ?? 0)|\(r.radiusM ?? 0)"
    }
}
