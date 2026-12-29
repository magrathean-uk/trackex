import CoreGraphics
import Foundation

/// Reduces a dense plotted run to what its width can show (#307): per pixel column the first and last sample and
/// the lowest and highest in between, in their original order, and every sample where the segment tag (the speed
/// band colour) changes. A run is never joined to another (a real gap is a separate run), and the model's samples
/// are untouched: only the drawn points are chosen, so the readout, figures and export keep every sample.
enum RunReduction {
    /// Pixel columns to reduce to: one a point of plot width keeps every shape the eye can tell apart.
    static func columns(plotWidth: CGFloat, scale: CGFloat = 1) -> Int { max(1, Int((plotWidth * scale).rounded(.up))) }

    /// Whether a run of `count` samples has more than four a column, so that reducing it saves enough to be worth it.
    static func isDense(count: Int, columns: Int) -> Bool { columns > 0 && count > 2 && count > 4 * columns }

    /// Indices into `run` to draw, ascending, always including the first and last. `tags[i]` belongs to the segment
    /// from sample `i` to `i + 1`; samples where it changes are kept. Returns every index when the run is not
    /// denser than four samples a column, because then reducing would save nothing worth the shape risk.
    static func indices<Tag: Equatable>(
        of run: [CGPoint], tags: [Tag]?, domain: ClosedRange<Double>, columns: Int
    ) -> [Int] {
        let count = run.count
        let all = Array(0..<count)
        let span = domain.upperBound - domain.lowerBound
        guard isDense(count: count, columns: columns), span > 0 else { return all }
        func column(_ i: Int) -> Int {
            let fraction = (Double(run[i].x) - domain.lowerBound) / span
            return min(columns - 1, max(0, Int((fraction * Double(columns)).rounded(.down))))
        }
        // Samples that stay whatever the width: the ends and every sample where the segment tag changes.
        var pinned: [Int] = [0]
        if let tags {
            for i in 1..<(count - 1) where tags[i - 1] != tags[i] { pinned.append(i) }
        }
        pinned.append(count - 1)
        var kept: [Int] = []
        for (from, to) in zip(pinned, pinned.dropFirst()) {
            kept.append(from)
            // Between two pinned samples every segment has one tag: reduce by pixel column.
            var start = from + 1
            while start < to {
                let here = column(start)
                var end = start, low = start, high = start
                while end + 1 < to, column(end + 1) == here {
                    end += 1
                    if run[end].y < run[low].y { low = end }
                    if run[end].y > run[high].y { high = end }
                }
                for i in Set([start, low, high, end]).sorted() { kept.append(i) }
                start = end + 1
            }
        }
        kept.append(count - 1)
        return kept
    }

    /// The reduced points with the segment tags that belong to them: a segment between two kept samples takes the
    /// tag of the original segment that ends at the later one, which equals every segment between them because a
    /// change of tag keeps its sample.
    static func reduce<Tag: Equatable>(
        _ run: [CGPoint], tags: [Tag]?, domain: ClosedRange<Double>, columns: Int
    ) -> (points: [CGPoint], tags: [Tag]?) {
        let kept = indices(of: run, tags: tags, domain: domain, columns: columns)
        guard kept.count < run.count else { return (run, tags) }
        return (kept.map { run[$0] }, tags.map { tags in kept.dropFirst().map { tags[$0 - 1] } })
    }
}
