import Foundation
import SwiftUI
import TrackexCore

/// Where the history on screen came from, when it was fetched and how much of it the map has confirmed. The
/// last confirmed refresh, the scope and the coverage are kept apart from the upload state (#292): an empty
/// outbox says nothing about whether the map finished loading.
public struct HistoryFreshness: Equatable, Sendable {
    /// What the map's read covers.
    public enum Scope: Equatable, Sendable {
        /// Every day, read as tracks.
        case wholeHistory
        /// Today's tracks, with the older routes drawn from hub tiles.
        case todayWithTiles
    }

    /// What leaves the map uncertain although something is shown; nil of these means complete as far as known.
    public enum Uncertainty: Equatable, Sendable {
        /// The saved copy shows instead of the hub's answer.
        case savedCopy(HistoryCacheCause?)
        /// The hub answered, but some of it came from the saved copy, the hub left days out, or the older routes are
        /// held back with the tiles.
        case partialReply
        /// A refresh failed and the lines on screen are from an earlier read.
        case refreshFailed
        /// A tile that should be drawn has not arrived.
        case tilesMissing
    }

    public var origin: HistoryOrigin
    public var fetchedAt: Date
    /// Why the saved copy is showing; nil while the hub's answer is.
    public var cause: HistoryCacheCause?
    /// The hub's reply was mixed with saved days or left days out (`HistoryValue.incomplete`), or the map holds the
    /// older routes back.
    public var partialReply: Bool
    /// The last refresh failed over geometry already on screen.
    public var refreshFailed: Bool
    /// A tile is missing after loading.
    public var tilesMissing: Bool
    /// The last complete answer from the hub; a failed attempt leaves it as it was.
    public var lastConfirmedAt: Date?
    public var scope: Scope

    public init(
        origin: HistoryOrigin, fetchedAt: Date, cause: HistoryCacheCause? = nil, partialReply: Bool = false,
        refreshFailed: Bool = false, tilesMissing: Bool = false, lastConfirmedAt: Date? = nil, scope: Scope = .wholeHistory
    ) {
        self.origin = origin
        self.fetchedAt = fetchedAt
        self.cause = cause
        self.partialReply = partialReply
        self.refreshFailed = refreshFailed
        self.tilesMissing = tilesMissing
        self.lastConfirmedAt = lastConfirmedAt
        self.scope = scope
    }

    /// True while the map shows the saved copy instead of the hub's answer.
    public var isSavedCopy: Bool { origin == .cache }

    /// True while the saved copy shows because the hub is slow, not because it cannot be reached.
    public var hubIsCatchingUp: Bool { isSavedCopy && cause == .slow }

    /// The first thing that stops the map claiming it is complete; nil when nothing does.
    public var uncertainty: Uncertainty? {
        if isSavedCopy { return .savedCopy(cause) }
        if refreshFailed { return .refreshFailed }
        if partialReply { return .partialReply }
        if tilesMissing { return .tilesMissing }
        return nil
    }

    /// True only when the hub's whole answer is on screen and nothing is known to be missing. Nothing about the
    /// upload queue can make this true.
    public var isConfirmedComplete: Bool { uncertainty == nil && lastConfirmedAt != nil }

    /// Settings' History reading: the confirmed time when complete, otherwise what is uncertain.
    public func reading(moment: (Date) -> String) -> String {
        switch uncertainty {
        case .savedCopy?: return "Saved copy"
        case .refreshFailed?: return "Refresh failed"
        case .partialReply?: return "Partly loaded"
        case .tilesMissing?: return "Some routes missing"
        case nil:
            guard let confirmed = lastConfirmedAt else { return "Not confirmed" }
            return "Updated \(moment(confirmed))"
        }
    }

    /// A second line for the uncertain readings: what was last confirmed, and over what.
    public func detail(moment: (Date) -> String) -> String? {
        let confirmed = lastConfirmedAt.map { "Last confirmed \(moment($0))." } ?? "Nothing confirmed yet."
        let scopeText = scope == .todayWithTiles ? " Today is read directly; older routes come from hub tiles." : ""
        switch uncertainty {
        case .savedCopy?: return nil
        case .refreshFailed?: return "The last refresh failed, so the routes shown may be out of date. \(confirmed)"
        case .partialReply?: return "Some days are still loading, so the map may not show everything. \(confirmed)"
        case .tilesMissing?: return "Some route tiles have not loaded, so part of the map may be blank. \(confirmed)"
        case nil: return scope == .todayWithTiles ? String(scopeText.dropFirst()) : nil
        }
    }

    /// The Settings headline when nothing else leads and the map is not confirmed complete; nil when it is.
    public var headline: String? {
        switch uncertainty {
        case .savedCopy?, nil: nil
        case .refreshFailed?: "Map may be out of date"
        case .partialReply?: "Map is still loading"
        case .tilesMissing?: "Some routes are missing"
        }
    }
}
