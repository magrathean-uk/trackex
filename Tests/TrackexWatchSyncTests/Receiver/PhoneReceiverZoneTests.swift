import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// The phone receiver with a zone on the route (see `PhoneReceiverTests`).
@Suite struct PhoneReceiverZoneTests {
    // MARK: Out of order through a zone

    /// Batches that arrive out of order reach `ZoneFilter` in sequence order, so the stored stream keeps the
    /// in-order one's outside fixes and its one break. A held batch loses its interior fixes before it is held
    /// (round 2 review), so a crossing inside it has no rim points.
    @Test(arguments: [[3, 1, 2], [2, 3, 1], [3, 2, 1]])
    func outOfOrderBatchesThroughAZoneStoreTheInOrderStream(order: [Int]) async throws {
        // About 11 m between points. Centred on point 15 with a 92 m radius: points 7 to 23 lie inside, and 6 and 24
        // are about 8 m outside, clear of the zone by more than their 6 m accuracy, so both rims are genuine.
        func spaced(_ second: Int) -> Point {
            var point = watchPoint(second)
            point.latitude = 50 + Double(second) * 0.0001
            return point
        }
        let zone = ZoneCircle(centre: spaced(15).coordinate, radiusMetres: 92)

        func run(_ order: [Int]) async throws -> [Point] {
            let h = try await ReceiverHarness(zones: [zone])
            try await h.launchPhone()
            var batches: [WatchBatch] = []
            for range in [0..<10, 10..<20, 20..<30] { batches.append(try await h.seal(range.map(spaced))) }
            for seq in order { try await h.transfer(batches[seq - 1]) }
            try await h.deliverLatestContext()
            #expect(await h.watch.unacknowledgedSeqs.isEmpty)
            let pending = try await h.pending()
            let install = await h.watch.installID.uuidString
            #expect(pending.allSatisfy { $0.uploadDeviceID == install })
            return pending
        }

        let inOrder = try await run([1, 2, 3])
        #expect(inOrder.filter(\.synthetic).count == 2)
        #expect(inOrder.filter(\.breakBefore).count == 1)
        #expect(inOrder.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(inOrder.filter { !$0.synthetic }.allSatisfy { !ZoneSet(circles: [zone]).withholds($0) })
        #expect(inOrder.filter { !$0.synthetic }.count == 13, "points 0 to 6 and 24 to 29")
        func fixes(_ points: [Point]) -> [Point] {
            points.filter { !$0.synthetic }.map { var p = $0; p.breakBefore = false; p.keep = false; p.uploadDeviceID = nil; return p }
        }
        let arrived = try await run(order)
        #expect(fixes(arrived) == fixes(inOrder))
        #expect(arrived.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })
        #expect(arrived.filter { !$0.synthetic }.allSatisfy { !ZoneSet(circles: [zone]).withholds($0) })
        #expect(arrived.filter(\.breakBefore).count == 1)
    }
}
