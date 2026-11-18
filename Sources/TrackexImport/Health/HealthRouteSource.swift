import Foundation
import TrackexCore
import TrackexStore

/// One location of a Health workout route (a `CLLocation` reduced to the fields trackex stores).
public struct HealthRoutePoint: Sendable, Hashable {
    public var timestamp: Date
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double?
    /// Metres; negative means unknown.
    public var horizontalAccuracy: Double
    /// Metres per second; negative means unknown.
    public var speed: Double
    /// Degrees; negative means unknown.
    public var course: Double

    public init(
        timestamp: Date, latitude: Double, longitude: Double, altitude: Double? = nil,
        horizontalAccuracy: Double = -1, speed: Double = -1, course: Double = -1
    ) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.course = course
    }
}

/// Routes added since an anchor, and the anchor that covers them. The anchor is opaque archived data.
public struct HealthRouteBatch: Sendable, Hashable {
    public var routeIDs: [UUID]
    public var newAnchor: Data

    public init(routeIDs: [UUID], newAnchor: Data) {
        self.routeIDs = routeIDs
        self.newAnchor = newAnchor
    }
}

public enum HealthImportError: Error, Equatable, Sendable, LocalizedError {
    /// The Health store cannot be read now (phone locked, protected data unavailable). Retry later.
    case storeInaccessible
    /// Any other read failure; the message is for the log.
    case readFailed(String)

    public var errorDescription: String? {
        switch self {
        case .storeInaccessible: "Health is locked right now. Unlock the phone and try again."
        case .readFailed: "Trackex could not read your workout routes from Health."
        }
    }
}

/// Health behind a protocol (HealthKit lives in `HealthKitRouteSource`); tests use a fake.
public protocol HealthRouteSource: Sendable {
    /// Workout route samples saved after `anchor` (nil: from the beginning).
    func routes(since anchor: Data?) async throws -> HealthRouteBatch
    /// Every point of one route, in any order.
    func points(ofRoute id: UUID) async throws -> [HealthRoutePoint]
    /// Registers background delivery for workout routes. `onChange` runs for every delivery and must
    /// call its argument once the work is finished.
    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws
}

/// The anchor and imported-route record, kept in the phone store.
public protocol HealthImportStateStoring: Sendable {
    func healthAnchor() async throws -> Data?
    func setHealthAnchor(_ anchor: Data) async throws
    func isRouteImported(_ uuid: UUID) async throws -> Bool
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws
}

extension PhoneStore: HealthImportStateStoring {}
