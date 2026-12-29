import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexTracking

/// Outputs never share a stored key, which is the millisecond and the source (#164).
@Suite struct PipelineTimestampTests {
    private func points(_ events: [LocationEvent]) -> [Point] {
        var pipeline = TrackingPipeline()
        return events.flatMap { pipeline.handle($0, now: Fix.start).points }
    }

    private func distinctKeys(_ points: [Point]) -> Bool {
        let keys = points.map(\.timestamp.epochMilliseconds)
        return zip(keys, keys.dropFirst()).allSatisfy { $0 < $1 }
    }

    /// Equal times, both sides that round to the fix's millisecond, and one that rounds past it.
    @Test(arguments: [0.0, 0.00025, -0.00025, 0.00075])
    func aFixAndItsArrivalMarkerAreBothStored(offset: Double) async throws {
        let out = points([Fix.event(at: 10, north: 0), .visit(.arrived, Fix.sample(at: 10 + offset, north: 0))])
        #expect(out.map(\.event) == [nil, .arrived])
        #expect(distinctKeys(out))
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(out, origin: .phone, endOfStream: true)
        #expect(try await store.pendingPoints().map(\.event) == [nil, .arrived])
    }

    @Test func aFixInTheMillisecondOfAMarkerFollowsIt() {
        let out = points([.visit(.arrived, Fix.sample(at: 10, north: 0)), Fix.event(at: 10.00025, north: 200)])
        #expect(out.map(\.event) == [.arrived, .left, nil])
        #expect(distinctKeys(out))
    }

    /// The fix is stamped a millisecond before local midnight (UTC+1), the marker moves to the next day.
    @Test func keysStayUniqueAcrossADayChange() {
        let midnight: TimeInterval = 54_000
        let out = points([
            Fix.event(at: midnight - 0.001, north: 0), .visit(.arrived, Fix.sample(at: midnight - 0.00075, north: 0))
        ])
        #expect(out.map(\.event) == [nil, .arrived])
        #expect(distinctKeys(out))
    }

    @Test func aReplayedFixAddsNothingAndARerunGivesTheSameKeys() {
        let events = [
            Fix.event(at: 10, north: 0), Fix.event(at: 10.00025, north: 0), .visit(.arrived, Fix.sample(at: 10, north: 0))
        ]
        let once = points(events)
        #expect(once.map(\.event) == [nil, .arrived])
        #expect(once == points(events))
    }
}
