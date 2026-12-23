import CoreLocation
import Foundation
import Synchronization
import Testing
@testable import TrackexImport

/// The parts of the HealthKit source that need no HealthKit.
@Suite struct HealthQueryPartsTests {
    private func mapped(_ error: any Error) -> HealthImportError {
        .reading(error, lockedDomain: "health", lockedCode: 6)
    }

    /// A locked phone defers the import; taken for any other error it would be reported as failed.
    @Test func onlyTheLockedErrorOfHealthMeansLocked() {
        #expect(mapped(NSError(domain: "health", code: 6)) == .storeInaccessible)
        for other in [NSError(domain: "health", code: 5), NSError(domain: "elsewhere", code: 6)] {
            guard case .readFailed = mapped(other) else {
                Issue.record("\(other) is not a locked store")
                continue
            }
        }
        #expect(mapped(HealthImportError.storeInaccessible) == .storeInaccessible)
    }

    @Test func theAnchorSurvivesItsArchiveAndNoneIsAnError() throws {
        let anchor = NSUUID()
        let data = try HealthAnchorCoding.data(anchor)
        #expect(try HealthAnchorCoding.anchor(NSUUID.self, from: data) == anchor)
        #expect(try HealthAnchorCoding.anchor(NSUUID.self, from: nil) == nil)
        #expect(throws: HealthImportError.self) { try HealthAnchorCoding.data(nil) }
    }

    @Test func aRouteInSeveralBatchesIsWholeOnlyAtTheLast() throws {
        func location(_ second: Double, verticalAccuracy: Double) -> CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 10, longitude: -30 + second), altitude: 12, horizontalAccuracy: 5,
                verticalAccuracy: verticalAccuracy, course: 90, speed: 2, timestamp: healthStart.addingTimeInterval(second))
        }
        let collector = LocationCollector()
        #expect(collector.add([location(0, verticalAccuracy: 3), location(1, verticalAccuracy: -1)], done: false) == nil)
        #expect(collector.add([], done: false) == nil)
        let points = try #require(collector.add([location(2, verticalAccuracy: 3)], done: true))
        #expect(points.map(\.timestamp) == (0..<3).map { healthStart.addingTimeInterval(Double($0)) })
        #expect(points.map(\.longitude) == [-30, -29, -28])
        #expect(points.map(\.altitude) == [12, nil, 12], "an altitude without a known accuracy is unknown")
        #expect(points.allSatisfy { $0.horizontalAccuracy == 5 && $0.speed == 2 && $0.course == 90 })
    }

    @Test func aQueryCancelledFirstNeverStartsAndARunningOneIsStopped() {
        let calls = Mutex<[String]>([])
        func gate() -> QueryGate {
            QueryGate(start: { calls.withLock { $0.append("start") } }, stop: { calls.withLock { $0.append("stop") } })
        }
        let early = gate()
        early.cancel()
        early.execute()
        #expect(calls.withLock { $0 }.isEmpty)
        let running = gate()
        running.execute()
        running.cancel()
        #expect(calls.withLock { $0 } == ["start", "stop"])
    }
}
