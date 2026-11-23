import Foundation
import SwiftUI
import TrackexCore

/// Where the history on screen came from and when it was fetched.
public struct HistoryFreshness: Equatable, Sendable {
    public var origin: HistoryOrigin
    public var fetchedAt: Date
    /// Why the saved copy is showing; nil while the hub's answer is.
    public var cause: HistoryCacheCause?

    public init(origin: HistoryOrigin, fetchedAt: Date, cause: HistoryCacheCause? = nil) {
        self.origin = origin
        self.fetchedAt = fetchedAt
        self.cause = cause
    }

    /// True while the map shows the saved copy instead of the hub's answer.
    public var isSavedCopy: Bool { origin == .cache }

    /// True while the saved copy shows because the hub is slow, not because it cannot be reached.
    public var hubIsCatchingUp: Bool { isSavedCopy && cause == .slow }
}
