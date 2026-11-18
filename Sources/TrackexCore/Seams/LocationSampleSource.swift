import Foundation

/// One position fix copied out of Core Location, so tracking never holds a `CLLocation`.
public struct LocationSample: Sendable, Hashable {
    public var timestamp: Date
    /// `TimeZone.current` offset at capture time.
    public var utcOffsetMinutes: Int
    public var latitude: Double
    public var longitude: Double
    public var altitude: Double?
    /// Metres; negative means unknown.
    public var horizontalAccuracy: Double
    /// Metres per second; negative means unknown.
    public var speed: Double
    /// Degrees; negative means unknown.
    public var course: Double
    public var isSimulated: Bool

    public init(
        timestamp: Date, utcOffsetMinutes: Int, latitude: Double, longitude: Double, altitude: Double?,
        horizontalAccuracy: Double, speed: Double, course: Double, isSimulated: Bool = false
    ) {
        self.timestamp = timestamp
        self.utcOffsetMinutes = utcOffsetMinutes
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.course = course
        self.isSimulated = isSimulated
    }
}

public enum LocationAuthorization: Sendable, Hashable {
    case notDetermined
    case denied
    case whenInUse
    case always
    /// Precise location is off.
    case reducedAccuracy
}

/// Why fixes cannot arrive. `unavailable` is transient; the others need G to change a setting.
public enum LocationBlock: Sendable, Hashable {
    case denied
    case reducedAccuracy
    case unavailable
}

public enum LocationEvent: Sendable, Hashable {
    case sample(LocationSample)
    /// Core Location reports the device stationary (true) or moving again (false).
    case stationary(Bool)
    /// A visit arrival or departure at the sample's position.
    case visit(PointEvent, LocationSample)
    case blocked(LocationBlock)
}

/// The Core Location sessions a recording holds for its whole length. Main-actor only.
@MainActor
public protocol LocationSessionHandle: AnyObject {
    /// Safe to call more than once.
    func invalidate()
}

/// Core Location behind a protocol (Teslatlas pattern). Production wraps Core Location under
/// `#if os(iOS) || os(watchOS)`; tests feed a scripted source on the macOS host.
public protocol LocationSampleSource: Sendable {
    func authorization() -> LocationAuthorization
    /// Creates the sessions a recording keeps (the Always service session; no background activity
    /// session, DEC-049). Called before
    /// `updates()` and synchronously within a background relaunch.
    @MainActor
    func beginSessions() -> any LocationSessionHandle
    /// Live updates plus significant-change and visit events. Cancelling the consuming task stops them.
    func updates() -> AsyncStream<LocationEvent>
    /// Stops full-accuracy updates and returns once the device has left every given zone
    /// (region exit or significant change). Throws `CancellationError` when cancelled.
    func waitUntilOutside(_ zones: [ZoneCircle]) async throws
}
