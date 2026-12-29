#if os(macOS)
import CoreGraphics

/// Segments of one synthetic tile merged as the hub merges them (docs/api/hub-v1.md, payload v2): a segment walked
/// either way is one, kept in the direction first added, weighted by every draw, with the newest day that drew it
/// and that day's speed bin.
struct BenchSegmentMerge {
    struct Ends: Hashable {
        var x1, y1, x2, y2: Int16

        /// The same ends whichever way the segment was walked.
        var undirected: Ends { (x2, y2) < (x1, y1) ? Ends(x1: x2, y1: y2, x2: x1, y2: y1) : self }

        /// A fixed spread over the tile, so a cut among equal weights does not keep one corner.
        fileprivate var spread: UInt64 {
            let packed = [x1, y1, x2, y2].reduce(UInt64(0)) { $0 << 16 | UInt64(UInt16(bitPattern: $1)) }
            var rng = SplitMix(seed: packed)
            return rng.next()
        }

        fileprivate var order: [Int16] { [x1, y1, x2, y2] }
    }

    struct Segment {
        var ends: Ends
        var weight: Int
        /// Index into the tile's days, newest first: the smaller is the newer.
        var day: UInt16
        var bin: UInt8
    }

    private var segments: [Ends: Segment] = [:]

    mutating func add(_ ends: Ends, day: UInt16, bin: UInt8) {
        let key = ends.undirected
        guard var held = segments[key] else {
            segments[key] = Segment(ends: ends, weight: 1, day: day, bin: bin)
            return
        }
        held.weight += 1
        if day < held.day {
            held.day = day
            held.bin = bin
        }
        segments[key] = held
    }

    /// At most `budget` segments, sorted by their ends: over it, the best of each day first (newest days first),
    /// then the heaviest of the rest; equal weights in a fixed order.
    func kept(budget: Int) -> [Segment] {
        var picked = Array(segments.values)
        if picked.count > budget {
            picked.sort { a, b in
                if a.weight != b.weight { return a.weight > b.weight }
                let left = a.ends.undirected, right = b.ends.undirected
                return left.spread != right.spread ? left.spread < right.spread : left.order.lexicographicallyPrecedes(right.order)
            }
            var seen = Set<UInt16>()
            var best: [Segment] = [], rest: [Segment] = []
            for segment in picked {
                if seen.insert(segment.day).inserted { best.append(segment) } else { rest.append(segment) }
            }
            best = Array(best.sorted { $0.day < $1.day }.prefix(budget))
            picked = best + rest.prefix(budget - best.count)
        }
        return picked.sorted { $0.ends.order.lexicographicallyPrecedes($1.ends.order) }
    }
}

enum BenchInk {
    /// True when no pixel of an RGBA bitmap has any alpha. A sparse sample answers for most inked tiles; only
    /// when it finds nothing is every pixel read, so a thin line between the samples is not called blank.
    static func isBlank(_ context: CGContext) -> Bool {
        guard let data = context.data else { return true }
        let bytes = data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height)
        func hasInk(rowStep: Int, columnStep: Int) -> Bool {
            for row in stride(from: 0, to: context.height, by: rowStep) {
                for column in stride(from: 0, to: context.width, by: columnStep)
                where bytes[row * context.bytesPerRow + column * 4 + 3] != 0 {
                    return true
                }
            }
            return false
        }
        return !hasInk(rowStep: 8, columnStep: 8) && !hasInk(rowStep: 1, columnStep: 1)
    }
}
#endif
