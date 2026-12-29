import Foundation
import TrackexCore

/// Phone to watch answer to a `PresencePing`, queued with `transferUserInfo` under its own key. WatchConnectivity
/// also travels over Wi-Fi and Apple's relay, so an answer alone does not show that the phone is near: it
/// echoes the ping's id and carries the phone's last known fix with the time the phone vouches for it
/// (`validAt`), and the watch compares that with its own fix (`verdict`). The watch keeps neither beyond
/// handling the answer.
public struct PresenceAnswer: Sendable, Hashable {
    public static let key = "presence_answer"
    static let latitudeKey = "lat"
    static let longitudeKey = "lon"
    static let accuracyKey = "accuracy"
    static let fixAtKey = "fix_at"
    static let validAtKey = "valid_at"

    /// Far needs the two fixes more than this far apart, plus both accuracies and the time margin.
    public static let farMetres: Double = 150
    /// Metres added for every second between the two fixes' times (a fast trip moves this far).
    public static let metresPerSecond: Double = 40
    /// Each fix counts only when its time is at most this long before the answer arrived.
    public static let currentFor: TimeInterval = 30

    /// A position with its horizontal accuracy in metres (negative: unknown) and its time.
    public struct Fix: Sendable, Hashable, Codable {
        public var latitude: Double
        public var longitude: Double
        public var horizontalAccuracy: Double
        public var timestamp: Date

        public init(latitude: Double, longitude: Double, horizontalAccuracy: Double, timestamp: Date) {
            self.latitude = latitude
            self.longitude = longitude
            self.horizontalAccuracy = horizontalAccuracy
            self.timestamp = timestamp
        }

        public init(_ point: Point) {
            self.init(
                latitude: point.latitude, longitude: point.longitude, horizontalAccuracy: point.horizontalAccuracy,
                timestamp: point.timestamp)
        }

        /// A fix that can be compared: a real coordinate with a known accuracy.
        public var isUsable: Bool {
            horizontalAccuracy >= 0 && horizontalAccuracy.isFinite
                && (-90...90).contains(latitude) && (-180...180).contains(longitude)
        }

        /// Haversine distance in metres.
        public func distance(to other: Fix) -> Double {
            let lat1 = latitude * .pi / 180
            let lat2 = other.latitude * .pi / 180
            let dLat = lat2 - lat1
            let dLon = (other.longitude - longitude) * .pi / 180
            let h = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
            return 2 * Contract.earthRadiusMetres * asin(min(1, sqrt(h)))
        }

        /// The newest usable fix of `fixes`, or nil when none is usable.
        public static func newest(_ fixes: Fix?...) -> Fix? {
            fixes.compactMap { $0 }.filter(\.isUsable).max { $0.timestamp < $1.timestamp }
        }
    }

    public enum Verdict: String, Sendable, Hashable {
        case near, far
    }

    /// The ping this answers.
    public var pingID: UUID
    /// The phone's last known fix; nil when it has none.
    public var fix: Fix?
    /// When the phone says it was still at `fix`: now when its tracking engine is paused or asleep in a zone
    /// (it has not moved since), otherwise the fix's own time. Nil exactly when `fix` is nil.
    public var validAt: Date?

    public init(pingID: UUID, fix: Fix?, validAt: Date? = nil) {
        self.pingID = pingID
        self.fix = fix
        self.validAt = fix == nil ? nil : validAt ?? fix?.timestamp
    }

    /// Far only when the phone's fix is current (vouched for at most `currentFor` before `arrival`), the watch's
    /// own fix is at most `currentFor` old, and the two lie more than `farMetres` plus both accuracies plus
    /// `metresPerSecond` for every second between their times apart. Anything else is near.
    public func verdict(watch: Fix?, at arrival: Date) -> Verdict {
        judged(watch: watch, at: arrival).verdict
    }

    /// Near with evidence: both fixes usable and current (as for `verdict`) and at most `farMetres` apart. The
    /// fallback near (no phone fix, or a stale one) proves nothing, so only this may end a tracking stretch.
    public func provesNear(watch: Fix?, at arrival: Date) -> Bool {
        judged(watch: watch, at: arrival).proven
    }

    /// `verdict` and `provesNear` from one distance, measured only when both fixes are current.
    private func judged(watch: Fix?, at arrival: Date) -> (verdict: Verdict, proven: Bool) {
        guard let fix, let validAt, let watch,
              Self.isCurrent(validAt, at: arrival), Self.isCurrent(watch.timestamp, at: arrival),
              let gap = distance(watch: watch) else { return (.near, false) }
        let margin = Self.metresPerSecond * abs(validAt.timeIntervalSince(watch.timestamp))
        let far = gap > Self.farMetres + fix.horizontalAccuracy + watch.horizontalAccuracy + margin
        return (far ? .far : .near, gap <= Self.farMetres)
    }

    /// The policy event the watch app dispatches for this answer: the verdict and its proof, both judged against the
    /// watch's own fix at `arrival`. One mapping for the app and the host tests, so a fallback near can never reach
    /// the policy as proven without a test noticing (#156).
    public func policyEvent(watch: Fix?, at arrival: Date) -> WatchTrackingPolicy.Event {
        let (verdict, proven) = judged(watch: watch, at: arrival)
        return .presenceAnswer(pingID: pingID, verdict: verdict, proven: proven)
    }

    /// What `presence_answer` logs about the phone's nearness: the very proof the policy is given (the `proven` of
    /// `policyEvent`), never a distance or a position, so a stale fix within the radius never reads as proven
    /// (round 4 low 1).
    public static func proximityFields(proven: Bool) -> [String: DiagnosticsValue] {
        ["proximity_proven": .bool(proven)]
    }

    /// Metres between the phone's fix and the watch's, when both are usable.
    public func distance(watch: Fix?) -> Double? {
        guard let fix, fix.isUsable, let watch, watch.isUsable else { return nil }
        return fix.distance(to: watch)
    }

    private static func isCurrent(_ time: Date, at arrival: Date) -> Bool {
        abs(arrival.timeIntervalSince(time)) <= currentFor
    }

    /// The `transferUserInfo` dictionary: the ping id, and the fix with its valid-at time when there is one.
    public var userInfo: [String: Any] {
        var info: [String: Any] = [Self.key: pingID.uuidString.lowercased()]
        if let fix {
            info[Self.latitudeKey] = fix.latitude
            info[Self.longitudeKey] = fix.longitude
            info[Self.accuracyKey] = fix.horizontalAccuracy
            info[Self.fixAtKey] = fix.timestamp.timeIntervalSince1970
            info[Self.validAtKey] = (validAt ?? fix.timestamp).timeIntervalSince1970
        }
        return info
    }

    /// The answer in a received dictionary, or nil when the dictionary is anything else. An answer from a phone
    /// build without `valid_at` vouches for the fix at its own time.
    public init?(userInfo: [String: Any]) {
        guard let text = userInfo[Self.key] as? String, let id = UUID(uuidString: text) else { return nil }
        let validSeconds = userInfo[Self.validAtKey] as? Double
        switch (userInfo.count, validSeconds) {
        case (1, _):
            self.init(pingID: id, fix: nil)
        case (5, nil), (6, .some):
            guard let lat = userInfo[Self.latitudeKey] as? Double, let lon = userInfo[Self.longitudeKey] as? Double,
                  let accuracy = userInfo[Self.accuracyKey] as? Double, let seconds = userInfo[Self.fixAtKey] as? Double,
                  lat.isFinite, lon.isFinite, accuracy.isFinite, seconds.isFinite,
                  (validSeconds ?? seconds).isFinite else { return nil }
            let fix = Fix(latitude: lat, longitude: lon, horizontalAccuracy: accuracy, timestamp: Date(timeIntervalSince1970: seconds))
            self.init(pingID: id, fix: fix, validAt: Date(timeIntervalSince1970: validSeconds ?? seconds))
        default:
            return nil
        }
    }
}
