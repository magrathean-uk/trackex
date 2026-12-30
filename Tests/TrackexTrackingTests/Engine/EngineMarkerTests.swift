import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// Still periods: one `arrived` and one `left` marker each, no points in between.
@MainActor
@Suite struct EngineMarkerTests {
    /// Runs a pipeline over `(now, event)` pairs and returns everything it emitted.
    func emit(_ script: [(TimeInterval, LocationEvent)], pipeline: TrackingPipeline = TrackingPipeline()) -> ([Point], TrackingPipeline) {
        var pipeline = pipeline
        var points: [Point] = []
        for (seconds, event) in script { points += pipeline.handle(event, now: Fix.time(seconds)).points }
        return (points, pipeline)
    }

    @Test func aStillPeriodYieldsExactlyOneArrivedAndOneLeftMarkerAndNoPoints() async {
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0),
            Fix.event(at: 10, north: 40),
            .stationary(true),
            Fix.event(at: 20, north: 42),
            Fix.event(at: 40, north: 45),
            .visit(.arrived, Fix.sample(at: 30, north: 41)),
            .stationary(false),
            Fix.event(at: 70, north: 70),                   // 30 m from the stay: still there
            .stationary(true),
            .stationary(false),
            Fix.event(at: 100, north: 150),                 // left the stay
            Fix.event(at: 110, north: 190)
        ]))
        let points = await rig.run()
        #expect(points.map(\.event) == [nil, nil, .arrived, .left, nil, nil])
        #expect(points.filter { $0.event == .arrived }.count == 1)
        #expect(points.filter { $0.event == .left }.count == 1)
        #expect(points.map(\.timestamp) == points.map(\.timestamp).sorted())
        #expect(Set(points.map(\.timestamp)).count == points.count, "no two outputs share a timestamp")
        let arrived = points[2], left = points[3]
        #expect(arrived.latitude == left.latitude && arrived.latitude == Fix.sample(at: 10, north: 40).latitude)
        #expect(arrived.speed == 0 && left.speed == 0 && arrived.source == .phone)
        #expect(left.timestamp == Fix.time(70), "last seen at the stay")
        #expect(points[4].timestamp == Fix.time(100))
        #expect(rig.engine.stay == nil)
    }

    /// Each row goes on from the same start: two fixes, then still from 25 s at the fix of 10 s.
    @Test func theMarkerTimes() {
        // swiftlint:disable:next large_tuple
        typealias Case = (
            name: String, then: [(TimeInterval, LocationEvent)], events: [PointEvent?], times: [TimeInterval],
            tolerance: TimeInterval)
        let cases: [Case] = [
            ("from the still and moving signals", [
                (300, .stationary(false)),                      // moving since 300 s
                (310, Fix.event(at: 310, north: 60)),           // 20 m: still at the stay
                (330, Fix.event(at: 330, north: 200))           // gone: left when last seen there, then this fix
            ], [nil, nil, .arrived, .left, nil], [0, 10, 25, 310, 330], 0),
            ("a fix with a speed places left where its travel began", [
                (600, .stationary(false)),
                (640, Fix.event(at: 640, north: 300))           // 260 m from the stay at 3 m/s: began about 87 s earlier
            ], [nil, nil, .arrived, .left, nil], [0, 10, 25, 640 - 260.0 / 3, 640], 0.01),
            ("the moving signal bounds a later travel estimate", [
                (600, .stationary(false)),
                (640, Fix.event(at: 640, north: 300, speed: 15))    // 260 m at 15 m/s is about 17 s: after the signal
            ], [nil, nil, .arrived, .left, nil], [0, 10, 25, 600, 640], 0),
            ("without a speed, left is at the moving signal", [
                (600, .stationary(false)),
                (640, Fix.event(at: 640, north: 300, speed: -1))    // no reference to derive a speed from
            ], [nil, nil, .arrived, .left], [0, 10, 25, 600], 0)
        ]
        let start: [(TimeInterval, LocationEvent)] = [
            (0, Fix.event(at: 0, north: 0)), (10, Fix.event(at: 10, north: 40)), (25, .stationary(true))
        ]
        for row in cases {
            let (points, pipeline) = emit(start + row.then)
            #expect(points.map(\.event) == row.events, "\(row.name)")
            #expect(points.count == row.times.count, "\(row.name)")
            for (point, time) in zip(points, row.times) {
                #expect(abs(point.timestamp.timeIntervalSince(Fix.time(time))) <= row.tolerance, "\(row.name): \(time) s")
            }
            #expect(points[3].timestamp > points[2].timestamp, "\(row.name): never before the arrival")
            #expect(pipeline.stay == nil, "\(row.name)")
        }
    }

    @Test func aLateOrRepeatedArrivalEmitsNothing() {
        let (points, _) = emit([
            (0, Fix.event(at: 0, north: 0)),
            (10, Fix.event(at: 10, north: 40)),
            (20, .visit(.arrived, Fix.sample(at: 5, north: 20))),     // older than the point at 10 s
            (30, .stationary(true)),
            (40, .visit(.arrived, Fix.sample(at: 35, north: 40)))     // the stay is already open
        ])
        #expect(points.map(\.event) == [nil, nil, .arrived])
    }

    @Test func coreLocationFlappingInOnePlaceAddsNoMarkers() {
        var script: [(TimeInterval, LocationEvent)] = [(0, Fix.event(at: 0, north: 0)), (5, .stationary(true))]
        for round in 1...20 {
            let t = TimeInterval(round * 60)
            script += [(t, .stationary(false)), (t + 5, Fix.event(at: t + 5, north: Double(round % 3) * 15)), (t + 30, .stationary(true))]
        }
        let (points, pipeline) = emit(script)
        #expect(points.map(\.event) == [nil, .arrived])
        #expect(pipeline.stay != nil)
    }

    @Test(arguments: 1...25)
    func outputsStrictlyIncreaseAndMarkersAlternate(seed: Int) {
        var random = SplitMix(seed: UInt64(seed))
        var script: [(TimeInterval, LocationEvent)] = []
        var t: TimeInterval = 0
        var north: Double = 0
        for _ in 0..<200 {
            t += Double(random.next() % 40)
            switch random.next() % 6 {
            case 0: script.append((t, .stationary(random.next() % 2 == 0)))
            case 1:
                let kind: PointEvent = random.next() % 2 == 0 ? .arrived : .left
                script.append((t, .visit(kind, Fix.sample(at: t - Double(random.next() % 30), north: north))))
            default:
                north += Double(random.next() % 90)
                script.append((t, Fix.event(at: t, north: north, accuracy: Double(random.next() % 70))))
            }
        }
        let (points, _) = emit(script)
        for (a, b) in zip(points, points.dropFirst()) {
            #expect(a.timestamp < b.timestamp)
        }
        let markers = points.compactMap(\.event)
        for (index, marker) in markers.enumerated() {
            #expect(marker == (index.isMultiple(of: 2) ? .arrived : .left))
        }
        var open = false
        for point in points {
            if point.event == .arrived { open = true } else if point.event == .left { open = false } else {
                #expect(!open, "no point between an arrived and its left marker")
            }
        }
    }
}

/// A small deterministic generator for the property test.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
