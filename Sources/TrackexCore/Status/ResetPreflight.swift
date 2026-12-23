import Foundation

/// The estimate behind the Reset Trackex confirmation (#288): how many points have not reached the hub, and how
/// sure each store is of its figure. A figure that could not be read is never shown as zero. Pure; the shell
/// gathers the inputs.
public struct ResetPreflight: Equatable, Sendable {
    /// How a count was learned.
    public enum Count: Equatable, Sendable {
        /// Read now.
        case confirmed(Int)
        /// An earlier reading that may be out of date.
        case lastKnown(Int)
        /// Could not be read at all.
        case unavailable
    }

    /// This iPhone's queue.
    public var phone: Count
    /// Of the phone's confirmed points, how many the hub refused (they are still unsent and will be erased).
    public var refused: Int
    /// The paired Apple Watch's report; nil when no Watch has reported, so a phone without one gets no
    /// Watch warning.
    public var watch: Count?

    public init(phone: Count, refused: Int = 0, watch: Count? = nil) {
        self.phone = phone
        self.refused = refused
        self.watch = watch
    }

    /// The points known to be unsent right now.
    public var confirmedPoints: Int {
        var total = 0
        for case let .confirmed(count) in [phone, watch].compactMap({ $0 }) {
            let (sum, overflow) = total.addingReportingOverflow(count)
            total = overflow ? .max : sum
        }
        return total
    }

    /// True when a participating store could not give a current figure.
    public var isUncertain: Bool {
        [phone, watch].compactMap { $0 }.contains { if case .confirmed = $0 { false } else { true } }
    }

    /// The Watch's count from its last report. `acknowledged` is what this phone has saved from that Watch
    /// (nil when it could not be read); `floor` is the Watch's own floor in the report. A phone that has saved
    /// past the floor since the report has already counted those points in its own queue, so the report is
    /// outdated and is kept as a last-known figure, never added again.
    public static func watchCount(report: (points: Int?, floor: Int?)?, acknowledged: Int?) -> Count? {
        guard let report else { return nil }
        guard let points = report.points, let floor = report.floor, let acknowledged else { return .unavailable }
        return acknowledged <= floor ? .confirmed(points) : .lastKnown(points)
    }

    // MARK: Words

    /// What erasing covers, ahead of any warning. The Apple Watch part names Trackex data only.
    public static let summary = "Erases history, zones and their iCloud Keychain copy, hub pairing and settings on this iPhone. "
        + "Also removes Trackex data from your Apple Watch, now if it is connected, otherwise the next time it connects. "
        + "If you use more than one Apple Watch, the others keep their Trackex data until you next use each with this "
        + "iPhone. They are erased then, before this iPhone takes any points from them. "
        + "This does not erase the watch itself. Other devices running Trackex can write their zones back. "
        + "Your history on the hub is kept."

    /// Under Reset Trackex in Settings: the broader scope, ahead of the confirmation that repeats it with counts.
    public static let settingsScope = "Erases history, zones, hub pairing and settings on this iPhone, and removes Trackex "
        + "data from your Apple Watch. Your history on the hub is kept."

    /// The same in sample mode, where Reset is not the way out of the sample: Connect your own hub is.
    public static let sampleScope = "Erases everything of yours on this iPhone, not only the sample data. "
        + "To leave the sample data, use Connect your own hub above."

    /// The queued notice after a reset, while the Watch has not yet confirmed its removal.
    public static let watchQueuedNotice = "Trackex data on this iPhone has been erased. Trackex data on your Apple Watch "
        + "will be removed the next time it connects to Trackex on this iPhone. This does not erase the watch itself, "
        + "and your history on the hub is kept."

    public var message: String {
        var parts = [Self.summary]
        if confirmedPoints > 0 {
            var line = confirmedPoints == 1
                ? "1 point is still waiting to reach your hub and will be erased."
                : "\(confirmedPoints.formatted()) points are still waiting to reach your hub and will be erased."
            if refused > 0 {
                line += refused == 1 ? " The hub refused 1 of them." : " The hub refused \(refused.formatted()) of them."
            }
            parts.append(line)
        }
        if let line = uncertainLine { parts.append(line) }
        return parts.joined(separator: "\n\n")
    }

    private var uncertainLine: String? {
        var notes: [String] = []
        switch phone {
        case .confirmed: break
        case let .lastKnown(count):
            notes.append("This iPhone's queue could not be read just now. It last had \(Self.points(count)) waiting.")
        case .unavailable:
            notes.append("This iPhone's queue could not be read.")
        }
        switch watch {
        case nil, .confirmed?: break
        case let .lastKnown(count)?:
            notes.append("Your Apple Watch's last report is out of date. It last had \(Self.points(count)) waiting.")
        case .unavailable?:
            notes.append("Your Apple Watch's waiting points are not known.")
        }
        guard !notes.isEmpty else { return nil }
        return (notes + ["Some points may be waiting to reach your hub, and would be erased."]).joined(separator: " ")
    }

    private static func points(_ count: Int) -> String { count == 1 ? "1 point" : "\(count.formatted()) points" }
}
