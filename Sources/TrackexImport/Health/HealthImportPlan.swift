import Foundation
import TrackexCore
import TrackexStore

public struct HealthImportReport: Sendable, Hashable {
    public var routesSeen = 0
    public var routesImported = 0
    /// Routes whose UUID was already recorded as imported (their points are not read again).
    public var routesAlreadyImported = 0
    public var pointsRead = 0
    public var stored = 0
    public var droppedInZone = 0
    public var droppedByTombstone = 0
    public var duplicates = 0
    /// Points left out: an impossible position or time, or a known accuracy worse than 100 m.
    public var skipped = 0
    /// Points left out because another recording of the same trip is held already (`RecordingCut`).
    public var overlapping = 0
    /// Routes Health could not read, while it could read others.
    public var routesUnreadable = 0
    /// How many of those are tried again at the next run, for which the anchor waits. The rest failed too often.
    public var routesToRetry = 0
    /// What held the whole run back before it read anything; nil when nothing did, and for a locked Health store.
    public var hold: HealthImportHold?
    public var anchorAdvanced = false
    /// The run was cancelled: every route counted above is whole and recorded, the rest is left for the
    /// next run and the anchor is unchanged.
    public var cancelled = false
    /// The zones or deletions changed since the confirmed preview: the run stopped before the next route (none
    /// when the plan was already stale), the anchor is unchanged and the owner previews again.
    public var rulesChanged = false

    public init() {}
}

/// A Health preview waiting for Import: what it showed and the routes it covers, from
/// `HealthRouteImporter.preview`. `HealthRouteImporter.importRoutes(of:)` commits exactly those routes.
public struct HealthImportPlan: Sendable, Hashable {
    public var preview: ImportPreview
    /// The previewed routes: added since `anchor` and not imported then.
    public var routeIDs: [UUID]
    /// The stored anchor the preview read from, and the one covering its routes.
    var anchor: Data?
    var newAnchor: Data
    /// The zones and deletions the preview was worked out under; nil checks nothing.
    var rules: PreviewRules?
    /// Keeps the previewed routes readable while this plan, or a copy of it, lives.
    var lease: HealthRouteLease?

    /// Internal: a plan made outside the importer would carry no rules revision, so its run would skip the check.
    init(preview: ImportPreview, routeIDs: [UUID], anchor: Data?, newAnchor: Data) {
        self.preview = preview
        self.routeIDs = routeIDs
        self.anchor = anchor
        self.newAnchor = newAnchor
    }

    /// Whether the zones and deletions are still the ones the preview showed; a failed read counts as changed.
    public func rulesUnchanged() async -> Bool {
        await rules?.unchanged() ?? true
    }
}

/// A preview's rules revision and the store it was read from; equal when the revisions are.
struct PreviewRules: Sendable, Hashable {
    let revision: StoreRulesRevision
    let previewer: any ImportPreviewing

    /// Whether the store's revision is still this one; a failed read counts as changed.
    func unchanged() async -> Bool { (try? await previewer.rulesRevision() == revision) ?? false }

    static func == (a: Self, b: Self) -> Bool { a.revision == b.revision }
    func hash(into hasher: inout Hasher) { hasher.combine(revision) }
}

/// A confirmed run's rules changed before its next route.
struct HealthRulesChanged: Error {}
