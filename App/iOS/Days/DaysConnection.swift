import Foundation
import Network
import Observation
import TrackexCore

/// Whether the phone knows it has no network path (`NWPathMonitor`, status unsatisfied). Days says "Offline"
/// only on this known disconnection; an ambiguous transport failure stays "Hub unreachable".
@MainActor
@Observable
final class NetworkPath {
    static let shared = NetworkPath()

    /// True only while the system reports no usable path; false while unknown.
    private(set) var isOffline = false
    @ObservationIgnored private let monitor = NWPathMonitor()

    /// The UI tests' launch argument, followed by `offline`; Debug builds only.
    static let uiTestArgument = "-trackexUITestNetwork"

    private init() {
        if UITestArguments.value(of: Self.uiTestArgument) == "offline" {
            isOffline = true
            return
        }
        monitor.pathUpdateHandler = { path in
            let offline = path.status == .unsatisfied
            Task { @MainActor in NetworkPath.shared.isOffline = offline }
        }
        monitor.start(queue: DispatchQueue(label: "trackex.network-path", qos: .utility))
    }
}

/// The Days data condition in words (docs/design/DESIGN.md, "Days", data conditions table).
enum DaysStateText {
    struct Message: Equatable {
        let symbol: String
        let title: String
        let detail: String
        /// Only pairing again can bring the days back: the message offers Settings > Hub.
        var needsPairing = false
    }

    /// The unavailable message when nothing could be read and nothing is saved, or when the hub's history is withheld.
    static func unavailable(offline: Bool, cause: HistoryCacheCause? = .unreachable, held: HistoryHeld? = nil) -> Message {
        if let held {
            return Message(
                symbol: held.cause?.symbolName ?? "lock.shield", title: "History is held", detail: held.detail,
                needsPairing: needsPairing(held.cause))
        }
        let failed = "Days could not be loaded."
        guard let cause else { return Message(symbol: "exclamationmark.triangle", title: "Days unavailable", detail: failed) }
        if cause == .unreachable {
            return offline
                ? Message(symbol: "wifi.slash", title: "Offline", detail: "No saved days on this iPhone.")
                : Message(symbol: "wifi.exclamationmark", title: "Hub unreachable", detail: failed)
        }
        return Message(
            symbol: cause.symbolName, title: savedReason(cause, offline: offline), detail: failed,
            needsPairing: needsPairing(cause))
    }

    /// The saved-days notice's cause: "Offline" only when the disconnection is known. Nil when neither the connection
    /// nor the pairing is to blame, such as a reply that could not be read.
    static func savedReason(_ cause: HistoryCacheCause?, offline: Bool) -> String {
        guard let cause else { return "Could not be refreshed" }
        return switch cause {
        case .slow: "Hub catching up"
        case .unreachable: offline ? "Offline" : "Hub unreachable"
        case .recoveryHeld: "History is held"
        case .notPaired, .unauthorized, .pinMismatch: "Pairing needed"
        }
    }

    /// The saved copy is shown because the pairing is gone: the notice offers Settings > Hub.
    static func needsPairing(_ cause: HistoryCacheCause?) -> Bool { cause?.needsPairing ?? false }

    /// The saved-days notice's glyph.
    static func savedSymbol(_ cause: HistoryCacheCause?, offline: Bool) -> String {
        guard let cause else { return "exclamationmark.triangle" }
        return cause == .unreachable && offline ? "wifi.slash" : cause.symbolName
    }
}

/// UI-test seam for the Days states the seeded hub cannot produce (`-trackexUITestDays <mode>`, Debug builds
/// only): `empty` answers an empty history, `unreachable` fails the history reads, `saved` serves the hub's
/// answer as the saved copy. Combine with `-trackexUITestNetwork offline` for the Offline wording.
enum DaysUITest {
    static let argument = "-trackexUITestDays"

    static var mode: DaysUITestHistory.Mode? {
        UITestArguments.value(of: argument).flatMap(DaysUITestHistory.Mode.init(rawValue:))
    }

    /// The history Days reads: `base`, or the override's stand-in.
    static func history(_ base: any HistoryReading) -> any HistoryReading {
        guard let mode else { return base }
        return DaysUITestHistory(base: base, mode: mode)
    }
}

struct DaysUITestHistory: HistoryReading {
    enum Mode: String { case empty, unreachable, saved }

    let base: any HistoryReading
    let mode: Mode

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        switch mode {
        case .empty: return HistoryValue(value: [], origin: .hub, fetchedAt: Date())
        case .unreachable: throw HubError.unreachable
        case .saved: return Self.saved(try await base.days(from: start, to: end))
        }
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { try await base.day(date) }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        switch mode {
        case .empty: return HistoryValue(value: TrackSet(period: period, level: level, days: []), origin: .hub, fetchedAt: Date())
        case .unreachable: throw HubError.unreachable
        case .saved: return Self.saved(try await base.tracks(period: period, level: level))
        }
    }

    /// Zones and deleted areas live on this phone. An unreachable hub fails the history reads above and
    /// leaves the rules readable, so the map can say the history could not be loaded.
    func clipCircles() async throws -> [ZoneCircle] {
        try await base.clipCircles()
    }

    func purgedAreas() async throws -> [PurgedArea] {
        try await base.purgedAreas()
    }

    func invalidate(after target: DeletionTarget) async { await base.invalidate(after: target) }

    private static func saved<Value: Sendable>(_ value: HistoryValue<Value>) -> HistoryValue<Value> {
        HistoryValue(value: value.value, origin: .cache, fetchedAt: value.fetchedAt, cacheCause: .unreachable)
    }
}
