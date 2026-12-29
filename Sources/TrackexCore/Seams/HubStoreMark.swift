import Foundation
import os

/// The hub database's mark (`Trackex-Store-Mark: <instance>.<deletions>`, issue #216): the instance is made once
/// per database and the count of deleted keys only rises while that database lives. A restart keeps both; an older
/// copy of the database restored under the same hub has a lower count, or a different instance. A hub that does
/// not send the header (an older or a managed one) gives no mark.
public struct HubStoreMark: Sendable, Hashable {
    public var instance: String
    public var deletions: Int64

    public init(instance: String, deletions: Int64) {
        self.instance = instance
        self.deletions = deletions
    }

    /// Nil unless the text is exactly `<instance>.<count>`.
    public init?(header: String?) {
        guard let header, let dot = header.lastIndex(of: "."), dot != header.startIndex,
              let count = Int64(header[header.index(after: dot)...]), count >= 0 else { return nil }
        let instance = String(header[..<dot])
        guard instance.count <= 64, instance.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { return nil }
        self.init(instance: instance, deletions: count)
    }
}

/// Collects the marks the replies of one operation carried, bound with `HubStoreMarks.$current` around a history
/// read or a delete, so an upload's reply never lands in it.
public final class HubStoreMarks: Sendable {
    @TaskLocal public static var current: HubStoreMarks?

    /// Only the newest arrival: nothing reads an earlier mark.
    private let seen = OSAllocatedUnfairLock<HubStoreMark?>(initialState: nil)

    public init() {}

    public func record(_ mark: HubStoreMark) { seen.withLock { $0 = mark } }
    /// The mark of the last reply to carry one, even when its count is lower than an earlier one (a restored hub),
    /// nil when no reply carried one.
    public var latest: HubStoreMark? { seen.withLock { $0 } }
}
