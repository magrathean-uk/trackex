import Foundation
import TrackexCore

/// The numbers behind the fixes of about a minute, for the `fix_summary` line, which carries no position.
/// A summary holds the fixes of one location demand only.
public struct FixSummary: Equatable, Sendable {
    /// One fix as the summary counts it.
    public struct Sample: Sendable {
        var accuracy: Double
        var fromPhone: Bool
        var fullAccuracy: Bool
        var kept: Bool
        /// The watch was already inside a zone when the fix arrived.
        var insideZone: Bool

        public init(accuracy: Double, fromPhone: Bool, fullAccuracy: Bool, kept: Bool, insideZone: Bool) {
            self.accuracy = accuracy
            self.fromPhone = fromPhone
            self.fullAccuracy = fullAccuracy
            self.kept = kept
            self.insideZone = insideZone
        }
    }

    static let interval: TimeInterval = 60

    private(set) var since: Date?
    public private(set) var demand: String?
    private(set) var fixes = 0
    private(set) var keptFixes = 0
    private(set) var fullAccuracyFixes = 0
    private(set) var phoneFixes = 0
    /// Full-accuracy fixes taken while the watch was already inside a zone (its GPS should be asleep).
    private(set) var fullInZoneFixes = 0
    private var accuracies: [Double] = []

    public init() {}

    public var isEmpty: Bool { fixes == 0 }

    public mutating func add(_ sample: Sample, demand: String, at now: Date) {
        if since == nil { since = now }
        self.demand = demand
        fixes += 1
        if sample.kept { keptFixes += 1 }
        if sample.fullAccuracy { fullAccuracyFixes += 1 }
        if sample.fromPhone { phoneFixes += 1 }
        if sample.fullAccuracy, sample.insideZone { fullInZoneFixes += 1 }
        if sample.accuracy >= 0 { accuracies.append(sample.accuracy) }
    }

    public func isDue(at now: Date) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) >= Self.interval
    }

    var medianAccuracy: Double? {
        guard !accuracies.isEmpty else { return nil }
        let sorted = accuracies.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    var bestAccuracy: Double? { accuracies.min() }

    public func fields(at now: Date) -> [String: DiagnosticsValue] {
        var fields: [String: DiagnosticsValue] = [
            "event": .string("fix_summary"), "fixes": .int(fixes), "kept": .int(keptFixes),
            "full_accuracy": .int(fullAccuracyFixes), "gps": .int(fixes - phoneFixes), "phone": .int(phoneFixes),
            "full_in_zone": .int(fullInZoneFixes), "demand": .string(demand ?? "none"),
            "window_s": .double(since.map { now.timeIntervalSince($0) } ?? 0)
        ]
        if let medianAccuracy { fields["accuracy_median"] = .double(medianAccuracy) }
        if let bestAccuracy { fields["accuracy_best"] = .double(bestAccuracy) }
        return fields
    }
}
