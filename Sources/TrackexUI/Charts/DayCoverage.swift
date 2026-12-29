import Foundation
import TrackexCore

/// What the Day details sheet says about the date it shows and how much of it was read (#303), beside the
/// two actions that touch it: Export GPX shares the points available here, cut by the owner's zones and
/// deleted areas; Delete This Day removes the whole date, whether or not it could be read. Pure, so the
/// wording follows the model's states and is tested without a view.
public struct DayCoverage: Equatable, Sendable {
    /// The sheet's title: the date, as the Day's own title shows it.
    public var title: String
    /// One short line on what the sheet shows; nil when it is the hub's complete, current answer.
    public var coverage: String?
    /// True while the figures are a copy, the phone's own points only or retained after a failed refresh.
    public var notFresh: Bool
    /// Under Export GPX; nil when the action is not offered.
    public var exportNote: String?
    /// Under the readings, when zones or deleted areas filter the line the map shows: what the totals count (#306).
    public var figuresNote: String?
    /// Under Delete This Day.
    public var deleteNote: String
    public var deleteConfirmTitle: String
    public var deleteConfirmMessage: String
}

extension DayCoverage {
    /// What the distance, duration and speeds count when the map's line is filtered. Zones only hide the line, so the
    /// figures still count the whole recorded day; a deleted area removes its points from the figures as well.
    public static func figuresNote(zones: Bool, deletedAreas: Bool) -> String? {
        switch (zones, deletedAreas) {
        case (false, false): nil
        case (true, false):
            "These figures count the whole recorded day, including parts inside your zones that the map hides."
        case (false, true):
            "These figures leave out points inside deleted areas, as the map does."
        case (true, true):
            "These figures count the whole recorded day, including parts inside your zones that the map hides, "
                + "but leave out points inside deleted areas."
        }
    }
}

extension DayModel {
    /// What may be said of the day's figures and speeds.
    public enum Readings: Equatable, Sendable {
        /// The day, or its rules, are being read: what an earlier read gave is withdrawn meanwhile.
        case reading
        /// `stats` and `chart` stand, also for a saved copy, a failed refresh and a day without points.
        case shown
        /// The read failed, or the day is being deleted or gone: nothing may be shown or claimed.
        case withdrawn
    }

    public var readings: Readings {
        if dayIsGone || deletion == .running { return .withdrawn }
        return switch phase {
        case .loading: .reading
        case .ready: .shown
        case .failed: .withdrawn
        }
    }

    /// The sheet's date and coverage for the current state.
    public var coverage: DayCoverage {
        let date = TrackexDateText.dayTitle(day)
        var parts: [String] = []
        switch phase {
        case .failed:
            parts.append("This day could not be read, so nothing is shown for it.")
        case .loading:
            parts.append("Reading this day.")
        case .ready:
            if deletion == .running {
                // The figures and the speeds are withdrawn meanwhile, so the line says why.
                parts.append("Deleting this day.")
            } else if cacheCause == .recoveryHeld {
                parts.append(HistoryCacheCause.recoveryHeld.dayCaption + ".")
            } else if fromCache {
                let cause = cacheCause ?? .unreachable
                parts.append((partial ? cause.partialDayCaption : cause.dayCaption) + ".")
            } else if partial {
                parts.append("Only this phone’s points are included.")
            }
            if refreshFailed {
                parts.append("The latest refresh failed, so this is what was read before.")
            }
            if hiddenCount > 0 {
                parts.append(hiddenCount == 1
                    ? "1 point is not shown because another source covers it."
                    : "\(hiddenCount.formatted()) points are not shown because another source covers them.")
            }
        }
        var unreadable = false
        if case .failed = phase { unreadable = true }
        let filtered = !(clipCircles.isEmpty && purgedAreas.isEmpty)
        let incomplete = fromCache || partial || refreshFailed
        let count = points.count
        var export: String?
        if canExport, !points.isEmpty {
            let available = count == 1 ? "the 1 point" : "the \(count.formatted()) points"
            export = (incomplete ? "Shares only \(available) available here" : "Shares \(available) of this day")
                + (filtered ? ", without those inside your zones or deleted areas." : ".")
            if incomplete { export? += " The file may not hold the whole day." }
        }
        let scope = "Deletes the whole of \(date), including points that could not be read here."
        return DayCoverage(
            title: date, coverage: parts.isEmpty ? nil : parts.joined(separator: " "),
            notFresh: incomplete || unreadable, exportNote: export,
            figuresNote: DayCoverage.figuresNote(zones: !clipCircles.isEmpty, deletedAreas: !purgedAreas.isEmpty),
            deleteNote: scope,
            deleteConfirmTitle: "Delete \(date)?",
            deleteConfirmMessage: "Every point of \(date) is removed from this phone now, including any this screen "
                + "could not read, and the hub is asked to remove them too. The hub confirms or refuses later, "
                + "and the day stays as it is until you confirm.")
    }
}
