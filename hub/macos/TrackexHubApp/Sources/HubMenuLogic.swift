import Foundation

/// What `trackex-hub status` reports (one JSON line; unknown keys are ignored). `running` is a connection
/// check on the configured port with the schema current (a hub still migrating reports false, `state` "migrating"):
/// something answers there. It is not the `/readyz` check that
/// `trackex-hub setup` waits for, so the menu says "answering", never "ready".
struct HubStatus: Decodable, Equatable {
    let version: String
    let hubUrl: String
    let lan: Bool
    let running: Bool
    let devicesActive: Int?
    let tlsPin: String?
}

/// How far the status read has got for one snapshot.
enum HubStatusRead: Equatable {
    /// Nothing to ask: the hub is not set up or its service is not loaded.
    case notAsked
    /// The read is under way and nothing is known yet.
    case checking
    /// The hub command answered.
    case answered(HubStatus)
    /// The hub command timed out or failed although the service is loaded.
    case failed
}

/// What the menu knows, gathered off the main thread. Pure data, so the wording and the Pair decision are
/// tested without a Mac UI (`HubMenuPlan`).
struct HubSnapshot: Equatable {
    /// False until the first gather has finished: nothing is known, so nothing is claimed.
    var read = false
    var configExists = false
    var installed = false
    var loaded = false
    var keepAwake = false
    /// Set when another install runs the hub (see `HubService.foreignOwner`).
    var foreignOwner: String?
    var statusRead = HubStatusRead.notAsked
    /// When the status read last finished (answered or failed).
    var checkedAt: Date?

    var status: HubStatus? {
        if case .answered(let status) = statusRead { return status }
        return nil
    }

    /// The five things the menu can say about the hub, in the order they become true.
    enum Readiness: Equatable {
        case notSetUp
        /// The service is not loaded.
        case stopped
        /// Loaded, and the first read has not come back.
        case checking
        /// Loaded, and nothing answers on the port yet.
        case starting
        /// Loaded, and the hub command could not tell: it may be slow or busy.
        case unavailable
        /// Loaded and the listener accepts connections. Not the `/readyz` check of `setup`.
        case answering
    }

    var readiness: Readiness {
        guard read else { return .checking }
        if !configExists && !installed { return .notSetUp }
        if !loaded { return .stopped }
        switch statusRead {
        case .notAsked, .checking: return .checking
        case .failed: return .unavailable
        case .answered(let status): return status.running ? .answering : .starting
        }
    }
}

/// The menu as a list of entries, in order. The delegate maps each id to its selector.
struct HubMenuPlan: Equatable {
    enum EntryID: Hashable {
        case note, pair, pairNote, setUp, managed, startOrStop, keepAwake
        case openLog, showData, removeService, deleteData, about, quitNote, quit
    }

    struct Entry: Equatable {
        var id: EntryID
        var title: String
        var enabled = true
        var detail: String?
        var checked = false
        var isSeparator = false
        /// Set where the title is an action that cannot be undone or reaches data.
        var keyEquivalent = ""

        static let separator = Entry(id: .note, title: "", enabled: false, isSeparator: true)
    }

    var entries: [Entry]

    /// What Pair a Phone needs, in words, or nil when it can be used.
    struct PairAvailability: Equatable {
        var enabled: Bool
        var reason: String?
    }

    static func pairAvailability(_ snapshot: HubSnapshot) -> PairAvailability {
        switch snapshot.readiness {
        case .notSetUp: return PairAvailability(enabled: false, reason: "Set up the hub first.")
        case .stopped: return PairAvailability(enabled: false, reason: "Start the hub to pair a phone.")
        case .checking: return PairAvailability(enabled: false, reason: "Checking the hub…")
        case .starting: return PairAvailability(enabled: false, reason: "The hub is not answering yet.")
        case .unavailable: return PairAvailability(enabled: false, reason: "The hub did not report. Try again shortly.")
        case .answering: return PairAvailability(enabled: true, reason: nil)
        }
    }

    /// The one line that says where the hub is. Management by another install is a separate entry, never part of
    /// this line, because it says nothing about whether the hub works.
    static func headline(_ snapshot: HubSnapshot) -> String {
        switch snapshot.readiness {
        case .notSetUp: "Hub not set up"
        case .stopped: "Hub stopped"
        case .checking: "Checking the hub…"
        case .starting: "Hub starting, not answering yet"
        case .unavailable: "Hub loaded, status not available"
        case .answering: "Hub answering"
        }
    }

    /// "Checking…" while a read runs, otherwise when the reading was last taken if it is not fresh.
    static func freshness(
        _ snapshot: HubSnapshot, refreshing: Bool, now: Date, calendar: Calendar = .current
    ) -> String? {
        let hasReading = snapshot.statusRead != .notAsked && snapshot.statusRead != .checking
        if refreshing, hasReading { return "Checking again…" }
        guard hasReading, let checked = snapshot.checkedAt, now.timeIntervalSince(checked) > staleAfter else {
            return nil
        }
        let time = calendar.isDate(checked, inSameDayAs: now)
            ? checked.formatted(date: .omitted, time: .shortened)
            : checked.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        return "Last checked \(time)"
    }

    /// A reading older than this is dated in the menu.
    static let staleAfter: TimeInterval = 45

    /// The paired-device line: nothing is said as a number unless the hub reported it.
    static func devicesLine(_ snapshot: HubSnapshot) -> String? {
        guard let status = snapshot.status else { return nil }
        guard let devices = status.devicesActive else { return "Paired devices: unknown" }
        return devices == 1 ? "1 paired device" : "\(devices) paired devices"
    }

    /// What Quit does, said in the menu without hovering.
    static func quitNote(_ snapshot: HubSnapshot) -> String {
        guard snapshot.read else { return "Quit closes this menu only. It does not change the hub." }
        return snapshot.loaded
            ? "Quit closes this menu only. The hub keeps running."
            : "Quit closes this menu only. The hub is not running."
    }

    static func make(_ snapshot: HubSnapshot, refreshing: Bool = false, now: Date = Date()) -> HubMenuPlan {
        var entries = [Entry(id: .note, title: headline(snapshot), enabled: false)]
        if let freshness = freshness(snapshot, refreshing: refreshing, now: now) {
            entries.append(Entry(id: .note, title: freshness, enabled: false))
        }
        if let status = snapshot.status {
            entries.append(Entry(id: .note, title: "Address: \(status.hubUrl)", enabled: false))
            if let devices = devicesLine(snapshot) { entries.append(Entry(id: .note, title: devices, enabled: false)) }
        }
        entries.append(.separator)
        let pair = pairAvailability(snapshot)
        if snapshot.foreignOwner != nil {
            entries.append(Entry(id: .pair, title: "Pair a Phone…", enabled: pair.enabled))
            if let reason = pair.reason { entries.append(Entry(id: .pairNote, title: reason, enabled: false)) }
            let byApp = snapshot.foreignOwner?.hasPrefix("Another copy") == true
            entries.append(Entry(
                id: .managed,
                title: byApp ? "Managed by Another Copy of Trackex Hub…" : "Managed by trackex-hub setup…",
                detail: snapshot.foreignOwner))
        } else if !snapshot.read {
            entries.append(Entry(id: .pair, title: "Pair a Phone…", enabled: false))
            if let reason = pair.reason { entries.append(Entry(id: .pairNote, title: reason, enabled: false)) }
        } else if snapshot.readiness == .notSetUp {
            entries.append(Entry(id: .setUp, title: "Set Up Hub…"))
        } else {
            entries.append(Entry(id: .pair, title: "Pair a Phone…", enabled: pair.enabled))
            if let reason = pair.reason { entries.append(Entry(id: .pairNote, title: reason, enabled: false)) }
            entries.append(Entry(id: .startOrStop, title: snapshot.loaded ? "Stop Hub" : "Start Hub"))
            entries.append(Entry(
                id: .keepAwake, title: "Keep Mac Awake While Hub Runs", enabled: snapshot.installed,
                checked: snapshot.keepAwake))
        }
        entries.append(.separator)
        entries.append(Entry(id: .openLog, title: "Open Hub Log"))
        entries.append(Entry(id: .showData, title: "Show Hub Data in Finder"))
        entries.append(Entry(
            id: .removeService, title: "Remove Hub Service…",
            enabled: snapshot.installed && snapshot.foreignOwner == nil))
        entries.append(Entry(id: .deleteData, title: "Delete Hub and Data…", enabled: snapshot.foreignOwner == nil))
        entries.append(.separator)
        entries.append(Entry(id: .about, title: "About Trackex Hub"))
        entries.append(Entry(id: .quitNote, title: quitNote(snapshot), enabled: false))
        entries.append(Entry(id: .quit, title: "Quit Trackex Hub", keyEquivalent: "q"))
        return HubMenuPlan(entries: entries)
    }
}

/// Which status reads may publish. One read at a time; an action that changes the service supersedes any read
/// started before it, so an old answer never replaces a newer one.
struct HubRefreshGate: Equatable {
    private var epoch = 0
    private var inFlight: Int?

    var isRefreshing: Bool { inFlight != nil }

    /// A token to start a read with, or nil when one is already running.
    mutating func begin() -> Int? {
        guard inFlight == nil else { return nil }
        inFlight = epoch
        return epoch
    }

    /// True when this read's result may be shown; either way the read is over.
    mutating func finish(_ token: Int) -> Bool {
        if inFlight == token { inFlight = nil }
        return token == epoch
    }

    /// A service action started or finished: results of reads begun earlier are stale. A read still running
    /// keeps the slot until it ends, so reads never overlap.
    mutating func supersede() { epoch += 1 }
}
