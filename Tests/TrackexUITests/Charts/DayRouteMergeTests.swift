import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// The original quadratic merge, kept as the oracle for `DayRoute.mergingShortStretches`.
private func referenceMerge(_ stretches: [[Point]]) -> [[Point]] {
    var result = stretches
    func seconds(_ stretch: [Point]) -> TimeInterval {
        guard let first = stretch.first, let last = stretch.last else { return 0 }
        return last.timestamp.timeIntervalSince(first.timestamp)
    }
    while result.count > 1,
          let shortest = result.indices.filter({ seconds(result[$0]) < DayRoute.minimumStretchSeconds })
              .min(by: { seconds(result[$0]) < seconds(result[$1]) }) {
        let before = shortest > 0 ? seconds(result[shortest - 1]) : -1
        let after = shortest + 1 < result.count ? seconds(result[shortest + 1]) : -1
        if before >= after {
            result[shortest - 1] += result[shortest].dropFirst()
            result.remove(at: shortest)
        } else {
            result[shortest + 1] = result[shortest] + result[shortest + 1].dropFirst()
            result.remove(at: shortest)
        }
    }
    return result
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("Day route stretch merging")
struct DayRouteMergeTests {
    /// A segment from (seconds, metres per second) steps: each edge lasts `seconds` at that speed.
    private func route(_ steps: [(seconds: Double, speed: Double)]) -> [Point] {
        var points = [ChartsFixture.point(0)]
        var time = 0.0, east = 0.0
        for step in steps {
            time += step.seconds
            east += step.seconds * step.speed
            points.append(ChartsFixture.point(time, east: east))
        }
        return points
    }

    private func expectSame(_ segment: [Point], sourceLocation: SourceLocation = #_sourceLocation) {
        let runs = DayRoute.runs(of: segment)
        #expect(DayRoute.mergingShortStretches(runs) == referenceMerge(runs), sourceLocation: sourceLocation)
        #expect(DayRoute.stretches(of: segment) == referenceMerge(runs), sourceLocation: sourceLocation)
    }

    @Test("Equal-length short runs merge in route order, and neighbour ties go to the earlier one")
    func ties() {
        expectSame(route([(10, 1), (10, 12), (10, 1), (10, 12), (10, 1), (10, 12), (40, 1)]))
        expectSame(route([(20, 1), (10, 12), (10, 30), (10, 1), (10, 12), (10, 30), (10, 1)]))
    }

    @Test("Short runs at either end fold into their only neighbour")
    func ends() {
        expectSame(route([(5, 12), (60, 1), (60, 12), (5, 1)]))
        expectSame(route([(5, 12), (5, 1), (60, 12)]))
        expectSame(route([(60, 12), (5, 1), (5, 12)]))
        expectSame(route([(5, 12), (5, 1)]))
    }

    @Test("Speeds alternating across a colour threshold collapse like the reference")
    func alternating() {
        var even: [(seconds: Double, speed: Double)] = []
        var uneven: [(seconds: Double, speed: Double)] = []
        for index in 0..<60 {
            let speed: Double = index % 2 == 0 ? 2 : 12
            even.append((seconds: 10, speed: speed))
            uneven.append((seconds: Double(5 + index % 7 * 5), speed: speed))
        }
        expectSame(route(even))
        expectSame(route(uneven))
    }

    @Test("Seeded random routes match the reference")
    func random() {
        var generator = SeededGenerator(state: 17)
        for _ in 0..<200 {
            let speeds: [Double] = [0.5, 2, 12, 30]
            var steps: [(seconds: Double, speed: Double)] = []
            for _ in 0..<Int.random(in: 2...120, using: &generator) {
                let seconds = Double(Int.random(in: 1...45, using: &generator))
                steps.append((seconds: seconds, speed: speeds[Int.random(in: 0..<4, using: &generator)]))
            }
            expectSame(route(steps))
        }
    }

    @Test("A dense route of 18,000 one-second alternating edges merges quickly and matches")
    func dense() {
        var steps: [(seconds: Double, speed: Double)] = []
        for index in 0..<18_000 { steps.append((seconds: 1, speed: index % 2 == 0 ? 2 : 12)) }
        let segment = route(steps)
        let started = Date()
        let stretches = DayRoute.stretches(of: segment)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(stretches.first?.first == segment.first)
        #expect(stretches.last?.last == segment.last)
        #expect(stretches.map(\.count).reduce(0, +) == segment.count + stretches.count - 1)
        #expect(stretches.allSatisfy { $0.count >= 2 })
    }
}
