import Foundation
import Testing
@testable import TrackexCore

/// Metres per degree of latitude with the contract radius.
private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func point(seconds: Double, northMetres: Double, accuracy: Double = 5, speed: Double = 1) -> Point {
    Point(timestamp: Date(epochMilliseconds: Int64(seconds * 1000)), utcOffsetMinutes: 0,
          latitude: 50 + northMetres / metresPerDegree, longitude: 10, altitude: nil,
          horizontalAccuracy: accuracy, speed: speed, course: 0, source: .phone)
}

/// The build 11 walk around its 182 s gap: one fix a second, walking at 1.15 m/s, standing still for 150 s
/// (accuracy about 1 m), then walking again.
private func walkWithAStop() -> [Point] {
    var fixes: [Point] = []
    var north = 0.0
    for second in 0..<400 {
        let standing = (100..<250).contains(second)
        if !standing { north += 1.15 }
        fixes.append(point(seconds: Double(second), northMetres: north, accuracy: standing ? 1 : 2.5,
                           speed: standing ? 0 : 1.15))
    }
    return fixes
}

/// The longest time between two consecutive kept points that both moved faster than 1 m/s (the pilot's rule).
private func longestMovingGap(_ kept: [Point]) -> TimeInterval {
    zip(kept, kept.dropFirst())
        .filter { $0.0.speed > 1 && $0.1.speed > 1 }
        .map { $0.1.timestamp.timeIntervalSince($0.0.timestamp) }
        .max() ?? 0
}

@Suite struct PointSpacingTests {
    private func spacing() -> PointSpacing {
        var s = PointSpacing()
        let kept1 = s.accept(point(seconds: 0, northMetres: 0))
        #expect(kept1)
        return s
    }

    @Test func firstPointIsKeptWhenAccurate() {
        var s = PointSpacing()
        let kept2 = s.accept(point(seconds: 0, northMetres: 0))
        #expect(kept2)
    }

    @Test func distanceBoundary() {
        var a = spacing()
        let kept3 = a.accept(point(seconds: 10, northMetres: 24.999))
        #expect(!kept3)
        var b = spacing()
        let kept4 = b.accept(point(seconds: 10, northMetres: 25.001))
        #expect(kept4)
    }

    @Test func timeBoundary() {
        var a = spacing()
        let kept6 = a.accept(point(seconds: 4.999, northMetres: 100))
        #expect(!kept6)
        var b = spacing()
        let kept7 = b.accept(point(seconds: 5, northMetres: 100))
        #expect(kept7)
        var c = spacing()
        let kept8 = c.accept(point(seconds: 0, northMetres: 100))
        #expect(!kept8)
    }

    @Test func accuracyBoundary() {
        var a = spacing()
        let kept9 = a.accept(point(seconds: 10, northMetres: 100, accuracy: 50))
        #expect(kept9)
        var b = spacing()
        let kept10 = b.accept(point(seconds: 10, northMetres: 100, accuracy: 50.01))
        #expect(!kept10)
        var c = spacing()
        let kept11 = c.accept(point(seconds: 10, northMetres: 100, accuracy: -1))
        #expect(!kept11)
        var d = PointSpacing()
        let kept12 = d.accept(point(seconds: 0, northMetres: 0, accuracy: 80))
        #expect(!kept12)
        #expect(d.lastKept == nil)
    }

    @Test func rejectedPointDoesNotMoveReference() {
        var s = spacing()
        let kept13 = s.accept(point(seconds: 10, northMetres: 20))
        #expect(!kept13)
        let kept14 = s.accept(point(seconds: 20, northMetres: 20, accuracy: 90))
        #expect(!kept14)
        let kept15 = s.accept(point(seconds: 30, northMetres: 26))
        #expect(kept15)
        #expect(s.lastKept?.timestamp == Date(epochMilliseconds: 30_000))
    }

    @Test func filterKeepsSubsetInOrderAndResetClears() {
        var s = PointSpacing()
        let input = [point(seconds: 0, northMetres: 0), point(seconds: 3, northMetres: 50), point(seconds: 6, northMetres: 30),
                     point(seconds: 12, northMetres: 55)]
        #expect(s.filter(input).map(\.timestamp.epochMilliseconds) == [0, 6000, 12000])
        s.reset()
        #expect(s.lastKept == nil)
    }

    @Test func aStopLeavesAMovingGapWithoutAHoldInterval() {
        // The cause of the build 11 walk's 182 s gap: spacing alone keeps nothing while the walker stands.
        var s = PointSpacing()
        let kept = walkWithAStop().filter { s.accept($0) }
        #expect(longestMovingGap(kept) > 60)
    }

    @Test func theWatchHoldKeepsMovingPointsWithinSixtySeconds() {
        var s = PointSpacing()
        var kept: [Point] = []
        var held = 0
        for fix in walkWithAStop() {
            guard let keep = s.keep(fix, holdAfter: PointSpacing.watchHoldSeconds) else { continue }
            kept.append(fix)
            if keep == .held { held += 1 }
        }
        #expect(longestMovingGap(kept) <= 60)
        let longest = zip(kept, kept.dropFirst()).map { $0.1.timestamp.timeIntervalSince($0.0.timestamp) }.max() ?? 0
        #expect(longest <= PointSpacing.watchHoldSeconds + 1)
        // Only the stop holds points: about one per 50 s of its 150 s.
        #expect(held == 3)
    }

    @Test func holdBoundaryAndAccuracy() {
        var a = spacing()
        #expect(a.keep(point(seconds: 49.999, northMetres: 3), holdAfter: 50) == nil)
        #expect(a.keep(point(seconds: 50, northMetres: 3), holdAfter: 50) == .held)
        #expect(a.lastKept?.timestamp == Date(epochMilliseconds: 50_000))
        #expect(a.keep(point(seconds: 60, northMetres: 30), holdAfter: 50) == .spaced)
        var b = spacing()
        #expect(b.keep(point(seconds: 120, northMetres: 3, accuracy: 51), holdAfter: 50) == nil)
        var c = spacing()
        #expect(c.keep(point(seconds: 120, northMetres: 3), holdAfter: nil) == nil)
    }

    /// Review of round 1: full tracking at 0.2 m/s, one accurate fix a second from the first. Holds every 50 s must
    /// not move the 25 m reference, or no point is ever spaced (movement) and the stillness rule ends the walk.
    @Test func aSlowWalkStillGivesASpacedPointEvery25Metres() {
        var s = PointSpacing()
        var spaced: [Double] = []
        var held = 0
        for second in 0...600 {
            switch s.keep(point(seconds: Double(second), northMetres: 0.2 * Double(second)), holdAfter: PointSpacing.watchHoldSeconds) {
            case .spaced: spaced.append(Double(second))
            case .held: held += 1
            case nil: break
            }
        }
        // 25 m at 0.2 m/s is 125 s (a second more where rounding leaves it a hair short of 25 m).
        let gaps = zip(spaced, spaced.dropFirst()).map { $1 - $0 }
        #expect(spaced.count == 5 && gaps.allSatisfy { (125...126).contains($0) }, "spaced at \(spaced)")
        #expect(held > 0)
        #expect(s.lastSpaced?.timestamp == Date(epochMilliseconds: Int64((spaced.last ?? 0) * 1000)))
    }

    /// Review of round 1: phone fixes 30 m apart and 4.9996 s apart, the first on a whole second, are 5 s apart at
    /// the wire's millisecond precision and both kept, as before the hold.
    @Test func intervalIsComparedInWholeMilliseconds() {
        func fix(_ seconds: Double, north: Double) -> Point {
            Point(timestamp: Date(timeIntervalSince1970: 1_795_000_000 + seconds), utcOffsetMinutes: 0,
                  latitude: 50 + north / metresPerDegree, longitude: 10, altitude: nil, horizontalAccuracy: 5,
                  speed: 6, course: 0, source: .phone)
        }
        var s = PointSpacing()
        let first = s.accept(fix(0, north: 0))
        let roundedUp = s.accept(fix(4.9996, north: 30))
        #expect(first && roundedUp)
        var t = PointSpacing()
        let start = t.accept(fix(0, north: 0))
        let roundedDown = t.accept(fix(4.9994, north: 30))
        #expect(start && !roundedDown)
    }
}
