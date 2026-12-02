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

/// One update stream and the producer behind it (N22). `finishProducing` is idempotent: it seals
/// admission, finishes the stream, unsubscribes the relay and cancels the producer. The consumer still
/// receives every event already buffered, in order, before the stream ends; only cancelling the
/// consuming task discards them.
public struct LocationSubscription: Sendable {
    public let stream: AsyncStream<LocationEvent>
    public let finishProducing: @Sendable () -> Void
    /// Events the stream's buffer dropped because it was full.
    public let overflow: @Sendable () -> Int
    /// The source's subscription count when this subscription was made: an unheard event observed at a
    /// lower epoch arrived before it and says nothing about it (`UnheardLocationEvent`).
    public let epoch: Int
    /// Events Core Location delivered before the consumer existed (the app's launch held them while its store
    /// opened), oldest first, each with the time it arrived. The consumer handles them before `stream`, at
    /// those times, so it sees the sequence it would have seen live.
    public let replay: [HeldLocationEvent]

    public init(
        stream: AsyncStream<LocationEvent>, finishProducing: @escaping @Sendable () -> Void,
        overflow: @escaping @Sendable () -> Int = { 0 }, epoch: Int = 0, replay: [HeldLocationEvent] = []
    ) {
        self.stream = stream
        self.finishProducing = finishProducing
        self.overflow = overflow
        self.epoch = epoch
        self.replay = replay
    }
}

/// An event held before its consumer existed, with the time it arrived.
public struct HeldLocationEvent: Sendable, Hashable {
    public var event: LocationEvent
    public var receivedAt: Date

    public init(_ event: LocationEvent, receivedAt: Date) {
        self.event = event
        self.receivedAt = receivedAt
    }
}

/// A significant-change or visit event that no open subscription heard: the event itself when it carried a
/// fix (a visit keeps its kind, so recovery can open the stay and save its marker), and the source's
/// subscription count when it arrived. The shell hands it to the engine.
public struct UnheardLocationEvent: Sendable, Hashable {
    /// `.sample` or `.visit`; nil for an event without a fix.
    public var event: LocationEvent?
    public var epoch: Int

    /// The event's fix, if it carried one.
    public var sample: LocationSample? {
        switch event {
        case .sample(let fix), .visit(_, let fix): fix
        case .stationary, .blocked, nil: nil
        }
    }

    public init(event: LocationEvent?, epoch: Int) {
        switch event {
        case .sample, .visit: self.event = event
        case .stationary, .blocked, nil: self.event = nil
        }
        self.epoch = epoch
    }

    public init(sample: LocationSample?, epoch: Int) {
        self.init(event: sample.map(LocationEvent.sample), epoch: epoch)
    }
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
    /// Live updates plus significant-change and visit events, as one closeable subscription.
    func updates() -> LocationSubscription
    /// Returns once the device has left every given zone. A newer registration cancels the previous wait.
    /// Cancelling a wait removes its own conditions and throws `CancellationError`.
    func waitUntilOutside(_ zones: [ZoneCircle]) async throws
}
