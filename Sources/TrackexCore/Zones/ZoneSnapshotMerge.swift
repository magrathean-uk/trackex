/// The launch restore rule (DEC-055): the higher revision wins, so a deleted zone never comes back from
/// an older snapshot.
public enum ZoneSnapshotMerge {
    public enum Action: Sendable, Hashable {
        /// The kept snapshot is newer: replace the local zones and revision with it.
        case adoptRemote
        /// The local store is newer, or nothing is kept yet: write the local snapshot.
        case writeLocal
        case none
    }

    /// `local` is the store's revision, `remote` the kept snapshot's (nil when there is none). A store that
    /// never held a zone (revision 0) writes nothing, so a fresh install cannot overwrite a kept snapshot that
    /// iCloud Keychain has not delivered yet.
    public static func merge(local: Int, remote: Int?) -> Action {
        guard let remote else { return local > 0 ? .writeLocal : .none }
        if remote > local { return .adoptRemote }
        if local > remote { return .writeLocal }
        return .none
    }
}
