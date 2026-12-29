import Foundation
import TrackexCore

/// A Day's lines prepared once for drawing (#307): every line cut at the antimeridian into pieces, and each long
/// piece's chunk boxes measured, so a tile draw tests boxes instead of scanning vertices. Bound to a `Revision`
/// (day, rules revision and a generation bumped by every read of the day), and built once when the day, the rules
/// or the units change, not per draw; a view of another revision, or of other lines, never uses it. Immutable:
/// replacing the model's index releases the old geometry once no draw holds it.
public final class DayRouteIndex: Sendable {
    /// What the preparation was made for.
    public struct Revision: Hashable, Sendable {
        public var day: LocalDay?
        public var rules: Int64?
        public var generation: UInt64

        public init(day: LocalDay?, rules: Int64?, generation: UInt64) {
            self.day = day
            self.rules = rules
            self.generation = generation
        }
    }

    /// The box of one chunk's coordinates and the vertex range `start...end` it covers.
    struct ChunkBox: Sendable {
        var south: Double, north: Double, west: Double, east: Double
        var start: Int, end: Int
    }

    /// One seam piece and, when long, its chunk boxes.
    struct Piece: Sendable {
        var coordinates: [Coordinate]
        var boxes: [ChunkBox]
    }

    public static let empty = DayRouteIndex(revision: Revision(day: nil, rules: nil, generation: 0), lines: [])

    public let revision: Revision
    /// The lines it was built from, to tell whether it belongs to the lines drawn. It shares the caller's storage.
    private let lines: [TrackLine]
    let pieces: [[Piece]]

    public init(revision: Revision, lines: [TrackLine]) {
        self.revision = revision
        self.lines = lines
        pieces = lines.map { line in
            guard line.coordinates.count >= 2 else { return [] }
            return GlowRenderCore.seamPieces(line.coordinates).filter { $0.count >= 2 }.map {
                Piece(coordinates: $0, boxes: GlowRenderCore.chunkBoxes(of: $0))
            }
        }
    }

    /// True when `lines` are the lines this was built from, every vertex included; an index of other lines is ignored.
    /// Arrays that share their storage compare equal without a look at their elements, so the Day map, which draws the
    /// array it built the index from, does not compare vertices on a draw.
    public func matches(_ lines: [TrackLine]) -> Bool { self.lines == lines }
}
