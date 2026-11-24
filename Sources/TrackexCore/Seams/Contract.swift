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
    /// Largest watch batch `seq`, `last_seq` or `acked_seq` (2^53 - 1, the largest integer every JSON reader keeps
    /// exact); the decoders refuse more, so the phone can always count one past an acknowledged sequence.
    /// On the watch (arm64_32) `Int` is 32 bits, so there the limit is `Int.max - 1`, which still leaves room for one more.
    public static let maxWatchSeq: Int = Int(clamping: min(Int64(9_007_199_254_740_991), Int64(Int.max) - 1))
    /// `device_id` of every imported point (`health`, `gpx`, `timeline`), whatever install sent it
    /// (DEC-054), so a re-import after a reinstall repeats its idempotency keys.
    public static let importDeviceID: String = "import"

    /// The `device_id` a point of `source` is uploaded under (interface 2): the phone install's identifier for phone
    /// and Overland points, the watch install's (`watchInstall`, the batch's `install_id`) for watch points (DEC-059),
    /// so a phone reinstall cannot store a retransmitted watch batch twice, and `importDeviceID` for imported ones.
    /// A watch point with no recorded watch install (stored before DEC-059) goes out under `install`, as it did.
    public static func uploadDeviceID(for source: PointSource, install: String, watchInstall: String? = nil) -> String {
        switch source {
        case .health, .gpx, .timeline: importDeviceID
        case .watch: watchInstall ?? install
        case .phone, .overland: install
        }
    }
}

/// The `device_id` of each point of one upload (interface 2, `Contract.uploadDeviceID`).
public struct UploadIdentity: Sendable, Hashable {
    /// The phone install's identifier.
    public var install: String
    /// The watch install of each watch point by timestamp, for points that do not carry their own
    /// (`Point.watchInstall`, which wins: two installs can have a watch point at one timestamp).
    public var watchInstalls: [Date: String]

    public init(install: String, watchInstalls: [Date: String] = [:]) {
        self.install = install
        self.watchInstalls = watchInstalls
    }

    public func deviceID(for point: Point) -> String {
        Contract.uploadDeviceID(
            for: point.source, install: install,
            watchInstall: point.source == .watch ? point.watchInstall ?? watchInstalls[point.timestamp] : nil)
    }
}
