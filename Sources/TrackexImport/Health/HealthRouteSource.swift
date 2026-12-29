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
    /// Keeps what the source needs to read these routes, for as long as the batch or a plan made from it lives.
    /// Nil for a source that keeps nothing.
    var lease: HealthRouteLease?

    public init(routeIDs: [UUID], newAnchor: Data) {
        self.routeIDs = routeIDs
        self.newAnchor = newAnchor
    }

    init(routeIDs: [UUID], newAnchor: Data, lease: HealthRouteLease?) {
        self.init(routeIDs: routeIDs, newAnchor: newAnchor)
        self.lease = lease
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
    /// The time zone the route's workout was done in; nil when Health does not have it.
    func timeZone(ofRoute id: UUID) async throws -> TimeZone?
    /// Told of an error the background delivery reports after it was registered, and whether it ends the delivery.
    /// Set before `startBackgroundDelivery`.
    func setDeliveryErrorHandler(_ handler: @escaping @Sendable (_ error: HealthImportError, _ ended: Bool) -> Void)
    /// Registers background delivery for workout routes. `onChange` runs for every delivery and must
    /// call its argument once the work is finished.
    func startBackgroundDelivery(
        onChange: @escaping @Sendable (_ finished: @escaping @Sendable () -> Void) -> Void
    ) async throws
}

extension HealthRouteSource {
    public func timeZone(ofRoute id: UUID) async throws -> TimeZone? { nil }
    public func setDeliveryErrorHandler(_ handler: @escaping @Sendable (_ error: HealthImportError, _ ended: Bool) -> Void) {}
}

/// The anchor and imported-route record, kept in the phone store.
public protocol HealthImportStateStoring: Sendable {
    func healthAnchor() async throws -> Data?
    func setHealthAnchor(_ anchor: Data) async throws
    func isRouteImported(_ uuid: UUID) async throws -> Bool
    /// Which of these routes are recorded as imported. A state that cannot look up several at once asks for each.
    func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID>
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws
    /// Records a route given up as unreadable: it is skipped from now on, but it is no proof that Health can be read.
    func markRouteExhausted(_ uuid: UUID) async throws
    /// Counts a failed read of the route and returns how many count so far. A state that keeps no count answers 1,
    /// so the route is tried again at every run.
    func routeReadFailed(_ uuid: UUID) async throws -> Int
    /// Takes over an anchor and routes recorded elsewhere, without replacing what is recorded here.
    func adoptHealthState(anchor: Data?, routes: [UUID]) async throws
}

extension HealthImportStateStoring {
    public func routeReadFailed(_ uuid: UUID) async throws -> Int { 1 }

    public func markRouteExhausted(_ uuid: UUID) async throws {
        try await markRouteImported(uuid, source: .health)
    }

    public func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID> {
        var imported: Set<UUID> = []
        for uuid in uuids {
            try Task.checkCancellation()
            if try await isRouteImported(uuid) { imported.insert(uuid) }
        }
        return imported
    }

    public func adoptHealthState(anchor: Data?, routes: [UUID]) async throws {
        for route in routes { try await markRouteImported(route, source: .health) }
        if let anchor, try await healthAnchor() == nil { try await setHealthAnchor(anchor) }
    }
}

extension PhoneStore: HealthImportStateStoring {}

extension GRDBPointSink: HealthImportStateStoring {}
