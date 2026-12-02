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
    }

    /// The unavailable message when nothing could be read and nothing is saved.
    static func unavailable(offline: Bool, recoveryHeld: Bool = false) -> Message {
        if recoveryHeld {
            return Message(symbol: "lock.shield", title: "History is held", detail: "Trackex could not verify the hub’s recovery.")
        }
        return offline
            ? Message(symbol: "wifi.slash", title: "Offline", detail: "No saved days on this iPhone.")
            : Message(symbol: "wifi.exclamationmark", title: "Hub unreachable", detail: "Days could not be loaded.")
    }

    /// The saved-days notice's cause: "Offline" only when the disconnection is known.
    static func savedReason(_ cause: HistoryCacheCause, offline: Bool) -> String {
        switch cause {
        case .slow: "Hub catching up"
        case .unreachable: offline ? "Offline" : "Hub unreachable"
        case .recoveryHeld: "History is held"
        case .notPaired, .unauthorized, .pinMismatch: "Pairing needed"
        }
    }

    /// The saved copy is shown because the pairing is gone: the notice offers Settings > Hub.
    static func needsPairing(_ cause: HistoryCacheCause) -> Bool {
        switch cause {
        case .notPaired, .unauthorized, .pinMismatch: true
        case .slow, .unreachable, .recoveryHeld: false
        }
    }

    /// The saved-days notice's glyph.
    static func savedSymbol(_ cause: HistoryCacheCause, offline: Bool) -> String {
        cause == .unreachable && offline ? "wifi.slash" : cause.symbolName
    }
}

/// UI-test seam for the Days states the seeded hub cannot produce (`-trackexUITestDays <mode>`, Debug builds
/// only): `empty` answers an empty history, `unreachable` fails every read, `saved` serves the hub's answer as
/// the saved copy. Combine with `-trackexUITestNetwork offline` for the Offline wording.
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

    struct Unreachable: Error {}

    let base: any HistoryReading
    let mode: Mode

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        switch mode {
        case .empty: return HistoryValue(value: [], origin: .hub, fetchedAt: Date())
        case .unreachable: throw Unreachable()
        case .saved: return Self.saved(try await base.days(from: start, to: end))
        }
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { try await base.day(date) }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        switch mode {
        case .empty: return HistoryValue(value: TrackSet(period: period, level: level, days: []), origin: .hub, fetchedAt: Date())
        case .unreachable: throw Unreachable()
        case .saved: return Self.saved(try await base.tracks(period: period, level: level))
        }
    }

    func clipCircles() async throws -> [ZoneCircle] {
        if mode == .unreachable { throw Unreachable() }
        return try await base.clipCircles()
    }

    func purgedAreas() async throws -> [PurgedArea] {
        if mode == .unreachable { throw Unreachable() }
        return try await base.purgedAreas()
    }

    func invalidate(after target: DeletionTarget) async { await base.invalidate(after: target) }

    private static func saved<Value: Sendable>(_ value: HistoryValue<Value>) -> HistoryValue<Value> {
        HistoryValue(value: value.value, origin: .cache, fetchedAt: value.fetchedAt, cacheCause: .unreachable)
    }
}
