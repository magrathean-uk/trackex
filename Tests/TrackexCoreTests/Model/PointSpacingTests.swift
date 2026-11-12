import Foundation
import Testing
@testable import TrackexCore

/// Metres per degree of latitude with the contract radius.
private let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

private func point(seconds: Double, northMetres: Double, accuracy: Double = 5) -> Point {
    Point(timestamp: Date(epochMilliseconds: Int(seconds * 1000)), utcOffsetMinutes: 0,
          latitude: 50 + northMetres / metresPerDegree, longitude: 10, altitude: nil,
          horizontalAccuracy: accuracy, speed: 1, course: 0, source: .phone)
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
}
