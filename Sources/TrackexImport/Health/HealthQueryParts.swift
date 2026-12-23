import CoreLocation
import Foundation

// What `HealthKitRouteSource` does around its queries, without HealthKit itself: that framework's code is compiled
// for the iPhone only, and the package's tests run on a Mac.

extension HealthImportError {
    /// The error a query failed with. Health on a locked phone answers `lockedCode` in `lockedDomain`; everything
    /// else is a read failure, with the detail kept for the log.
    static func reading(_ error: any Error, lockedDomain: String, lockedCode: Int) -> HealthImportError {
        if let known = error as? HealthImportError { return known }
        let bridged = error as NSError
        if bridged.domain == lockedDomain, bridged.code == lockedCode { return .storeInaccessible }
        return .readFailed(String(describing: error))
    }
}

/// The anchor of the route query as the data the import state keeps.
enum HealthAnchorCoding {
    /// Throws for a query that ended without an anchor: an archive of nothing could never be read back.
    static func data(_ anchor: (any NSObject & NSSecureCoding)?) throws -> Data {
        guard let anchor else { throw HealthImportError.readFailed("the route query returned no anchor") }
        return try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
    }

    static func anchor<Anchor: NSObject & NSSecureCoding>(_ type: Anchor.Type, from data: Data?) throws -> Anchor? {
        try data.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: type, from: $0) }
    }
}

/// Starts a query unless it was cancelled first, and stops it on cancel; the two never interleave.
final class QueryGate: @unchecked Sendable {
    private let start: () -> Void
    private let stop: () -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var executed = false

    init(start: @escaping () -> Void, stop: @escaping () -> Void) {
        self.start = start
        self.stop = stop
    }

    func execute() {
        lock.withLock {
            guard !cancelled else { return }
            executed = true
            start()
        }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if executed { stop() }
        }
    }
}

/// Collects one route's locations, which Health hands over in several batches.
final class LocationCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var points: [HealthRoutePoint] = []

    /// Returns every point once `done` is true, nil before.
    func add(_ locations: [CLLocation], done: Bool) -> [HealthRoutePoint]? {
        lock.withLock {
            points += locations.map {
                HealthRoutePoint(
                    timestamp: $0.timestamp, latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                    altitude: $0.verticalAccuracy >= 0 ? $0.altitude : nil, horizontalAccuracy: $0.horizontalAccuracy,
                    speed: $0.speed, course: $0.course)
            }
            return done ? points : nil
        }
    }
}
