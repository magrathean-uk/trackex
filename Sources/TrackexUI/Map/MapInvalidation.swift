#if os(iOS) || os(macOS)
import MapKit

/// Repaint areas, merged only where merging does not repaint much that did not change (#301): two tiles that arrive
/// far apart are two repaints, not one box over everything between them.
enum MapInvalidation {
    /// The largest share of a merged box that may be empty space: the union of two areas is used when it is no more
    /// than this many times what the two cover.
    static let wasteFactor = 1.5
    /// Past this many areas, one pass joins neighbours by the same rule and the rest are repainted as they are.
    static let comparisonLimit = 96

    /// `rects` merged where they overlap, touch or whose union is at most `wasteFactor` times their own area.
    /// Two areas that are both a line or a point cover nothing to weigh a union against, so they merge only where they
    /// overlap or touch: a union along one line is empty too, however far apart they are, until a halo widens it.
    /// Null rects are dropped. Every input is covered by an output; nothing outside the unions is added.
    static func coalesce(_ rects: [MKMapRect]) -> [MKMapRect] {
        var result = rects.filter { !$0.isNull }
        guard result.count > 1, result.count <= comparisonLimit else { return result }
        var merged = true
        while merged {
            merged = false
            outer: for i in result.indices {
                for j in result.indices where j > i {
                    let a = result[i], b = result[j]
                    let union = a.union(b)
                    let covered = area(a) + area(b)
                    if a.intersects(b) || touches(a, b) || (covered > 0 && area(union) <= covered * wasteFactor) {
                        result[i] = union
                        result.remove(at: j)
                        merged = true
                        break outer
                    }
                }
            }
        }
        return result
    }

    private static func area(_ rect: MKMapRect) -> Double { max(rect.width, 0) * max(rect.height, 0) }

    /// Whether the two are at most one map point apart. Both are widened, so that neither is a line without an area.
    private static func touches(_ a: MKMapRect, _ b: MKMapRect) -> Bool {
        a.insetBy(dx: -0.5, dy: -0.5).intersects(b.insetBy(dx: -0.5, dy: -0.5))
    }
}
#endif
