import Foundation

/// Fixed numbers of the frozen contract (docs/api/hub-v1.md). The hub, the phone and the
/// contract tools (tools/contract/reference.py) use the same values.
public enum Contract {
    /// Simplification tolerance per level 0, 1, 2 and 3, in metres.
    public static let simplificationTolerancesMetres: [Double] = [2, 8, 25, 60]
    /// `KEEP_MARGIN_M`: the level 3 tolerance. A point that, or whose raw edge to a neighbour,
    /// lies within this distance of a zone or deleted circle is `keep`.
    public static let keepMarginMetres: Double = 60
    /// A route segment ends where consecutive points are more than this far apart in time.
    public static let segmentGapSeconds: TimeInterval = 600
    /// Points of different sources this close in time overlap; the map shows the higher priority one.
    public static let sourceOverlapSeconds: TimeInterval = 120
    /// Radius for the per-line `visits` count of `GET /v1/tracks`.
    public static let visitRadiusMetres: Double = 50
    /// A line touching a circle's rim within this distance does not enter it (coordinate rounding).
    public static let rimToleranceMetres: Double = 0.1
    /// Mean Earth radius for haversine distances and the local equirectangular projection.
    public static let earthRadiusMetres: Double = 6_371_008.8
    /// Most features in one `POST /v1/ingest/overland` batch.
    public static let maxOverlandFeatures = 1000
    /// Most points in one watch-to-phone batch.
    public static let maxWatchBatchPoints = 500
    /// Allowed radius of a zone or delete-area circle, in metres.
    public static let circleRadiusRange: ClosedRange<Double> = 10...5000
    /// `schema` value of the phone's application context, and of a watch context without a floor.
    public static let watchContextSchema = 1
    /// `schema` value of the watch's application context with `acked_seq`, its floor (DEC-056).
    public static let watchFloorContextSchema = 2
    /// `device_id` of every imported point (`health`, `gpx`, `timeline`), whatever install sent it
    /// (DEC-054), so a re-import after a reinstall repeats its idempotency keys.
    public static let importDeviceID: String = "import"

    /// The `device_id` a point of `source` is uploaded under (interface 2): the install's identifier
    /// for live and Overland points, `importDeviceID` for imported ones.
    public static func uploadDeviceID(for source: PointSource, install: String) -> String {
        switch source {
        case .health, .gpx, .timeline: importDeviceID
        case .phone, .watch, .overland: install
        }
    }
}
