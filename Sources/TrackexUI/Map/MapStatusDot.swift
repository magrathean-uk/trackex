import Foundation
import SwiftUI
import TrackexCore

/// Where the history on screen came from and when it was fetched.
public struct HistoryFreshness: Equatable, Sendable {
    public var origin: HistoryOrigin
    public var fetchedAt: Date
    /// Why the saved copy is showing; nil while the hub's answer is.
    public var cause: HistoryCacheCause?

    public init(origin: HistoryOrigin, fetchedAt: Date, cause: HistoryCacheCause? = nil) {
        self.origin = origin
        self.fetchedAt = fetchedAt
        self.cause = cause
    }

    /// True while the map shows the saved copy instead of the hub's answer.
    public var isSavedCopy: Bool { origin == .cache }

    /// True while the saved copy shows because the hub is slow, not because it cannot be reached.
    public var hubIsCatchingUp: Bool { isSavedCopy && cause == .slow }
}

/// Everything the status dot reads (docs/design/DESIGN.md, the map's status dot).
public struct MapStatusInputs: Equatable, Sendable {
    /// Nil until the outbox reported its first status.
    public var outbox: OutboxStatus?
    /// Nil until the map read its first history.
    public var history: HistoryFreshness?
    public var notificationsAllowed: Bool
    public var trackingRuns: Bool

    public init(
        outbox: OutboxStatus? = nil, history: HistoryFreshness? = nil,
        notificationsAllowed: Bool = true, trackingRuns: Bool = true
    ) {
        self.outbox = outbox
        self.history = history
        self.notificationsAllowed = notificationsAllowed
        self.trackingRuns = trackingRuns
    }
}

/// The status dot's state. Hidden when the last upload attempt succeeded, no deletion is pending,
/// no point is quarantined, the map is not showing cached history, notifications are allowed and
/// tracking runs. Red when points are quarantined or tracking stopped; amber for anything else.
///
/// `OutboxStatus` carries no result of the last attempt, so a waiting point or queued operation
/// counts as an attempt that has not succeeded yet; an unreachable hub shows as cached history.
public struct MapStatusDotState: Equatable, Sendable {
    public enum Level: Equatable, Sendable {
        case hidden
        case pending
        case error
    }

    public let level: Level
    /// The waiting point count the dot shows while the hub is unreachable.
    public let waitingCount: Int?
    /// What VoiceOver reads, for example "312 points waiting, hub unreachable".
    public let accessibilityLabel: String

    public init(_ inputs: MapStatusInputs) {
        let outbox = inputs.outbox ?? OutboxStatus()
        let quarantined = outbox.quarantinedPoints > 0 || outbox.quarantinedOperations > 0
        let unreachable = inputs.history?.isSavedCopy ?? false
        let uploadWaits = outbox.pendingPoints > 0 || outbox.queuedOperations > 0

        var parts: [String] = []
        if !inputs.trackingRuns { parts.append("Tracking stopped") }
        if outbox.quarantinedPoints > 0 {
            parts.append("\(Self.points(outbox.quarantinedPoints)) held back")
        } else if outbox.quarantinedOperations > 0 {
            parts.append("Upload held back")
        }
        if outbox.pendingPoints > 0 { parts.append("\(Self.points(outbox.pendingPoints)) waiting") }
        if outbox.pendingDeletions > 0 {
            let noun = outbox.pendingDeletions == 1 ? "deletion" : "deletions"
            parts.append("\(outbox.pendingDeletions) \(noun) pending")
        }
        if outbox.pendingPoints == 0, outbox.pendingDeletions == 0, outbox.queuedOperations > 0 {
            parts.append("Upload waiting")
        }
        if unreachable { parts.append(inputs.history?.hubIsCatchingUp == true ? "hub catching up" : "hub unreachable") }
        if !inputs.notificationsAllowed { parts.append("notifications off") }

        if !inputs.trackingRuns || quarantined {
            level = .error
        } else if uploadWaits || outbox.pendingDeletions > 0 || unreachable || !inputs.notificationsAllowed {
            level = .pending
        } else {
            level = .hidden
        }
        waitingCount = level != .hidden && unreachable && outbox.pendingPoints > 0 ? outbox.pendingPoints : nil
        accessibilityLabel = level == .hidden ? "" : Self.sentence(parts)
    }

    private static func points(_ count: Int) -> String {
        count == 1 ? "1 point" : "\(count.formatted()) points"
    }

    private static func sentence(_ parts: [String]) -> String {
        let joined = parts.joined(separator: ", ")
        return joined.prefix(1).uppercased() + joined.dropFirst()
    }
}

/// The map's top-left status dot: a floating circle holding a `statusPending` or `statusError` dot
/// and, while the hub is unreachable, the waiting point count. It draws nothing when hidden.
public struct MapStatusDot: View {
    private let state: MapStatusDotState
    private let action: () -> Void

    public init(state: MapStatusDotState, action: @escaping () -> Void) {
        self.state = state
        self.action = action
    }

    public var body: some View {
        if state.level != .hidden {
            Button(action: action) {
                HStack(spacing: TTSpace.xs) {
                    marker
                    if let count = state.waitingCount {
                        Text(count.formatted())
                            .font(TTType.stripLabel)
                            .foregroundStyle(Color.textPrimary)
                    }
                }
                .padding(.horizontal, state.waitingCount == nil ? 0 : TTSpace.m)
                .frame(minWidth: TTLayout.floatingButton, minHeight: TTLayout.floatingButton)
                .background(TTUI.barSurface, in: Capsule())
                .overlay { Capsule().stroke(TTUI.hairline, lineWidth: 0.5) }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state.accessibilityLabel)
            .accessibilityHint("Opens Sync")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("map.statusDot")
        }
    }

    /// A 10 pt dot (docs/design/DESIGN.md): `statusPending` while something waits, `statusError` for an error.
    /// The 44 pt button around it is the tap target; VoiceOver carries the state in words.
    private var marker: some View {
        Circle()
            .fill(state.level == .error ? Color.statusError : Color.statusPending)
            .frame(width: TTLayout.statusDot, height: TTLayout.statusDot)
    }
}
