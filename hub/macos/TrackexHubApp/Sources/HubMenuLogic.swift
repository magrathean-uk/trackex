import Foundation

/// What `trackex-hub status` reports (one JSON line; unknown keys are ignored). `running` means that this hub
/// answers on its port with the certificate that phones pin, and that its database is up to date.
struct HubStatus: Decodable, Equatable {
    let version: String
    let hubUrl: String
    let lan: Bool
    let running: Bool
    /// Why `running` is false. "port_taken" (another program answers on the port), "not_ready" (the hub answers
    /// but cannot serve its history) and "migrating" (its database is being brought up to date) have a headline
    /// of their own; any other word reads as starting.
    var state: String?
    let devicesActive: Int?
    let tlsPin: String?
    /// When the hub's `backup` last wrote a copy, in UTC; nil when it never did or the hub cannot tell.
    var lastBackup: String?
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
    /// The hub ended with an error and waits to be started again (`HubJob.isFailing`).
    var failing = false
    /// The last line of the hub's log, read only while it is failing.
    var lastLogLine: String?
    /// When the status read last finished (answered or failed).
    var checkedAt: Date?

    var status: HubStatus? {
        if case .answered(let status) = statusRead { return status }
        return nil
    }

    /// What the menu can say about the hub, in the order they become true.
    enum Readiness: Equatable {
        case notSetUp
        /// The service is not loaded.
        case stopped
        /// Loaded, and the first read has not come back.
        case checking
        /// Loaded, and another program answers on the hub's port, so the hub cannot start.
        case portTaken
        /// Loaded, and the hub ended with an error. launchd tries again by itself.
        case failing
        /// Loaded, and the hub does not answer yet.
        case starting
        /// Loaded, and the hub is changing its database to a new version. It must not be stopped.
        case migrating
        /// The hub answers but cannot serve its history.
        case notReady
        /// Loaded, and the hub command could not tell: it may be slow or busy.
        case unavailable
        /// Loaded, and the hub itself answers.
        case answering
    }

    var readiness: Readiness {
        guard read else { return .checking }
        if !configExists && !installed { return .notSetUp }
        if !loaded { return .stopped }
        if status?.running == true { return .answering }
        if status?.state == "port_taken" { return .portTaken }
        if failing { return .failing }
        switch statusRead {
        case .notAsked, .checking: return .checking
        case .failed: return .unavailable
        case .answered(let status):
            switch status.state {
            case "not_ready": return .notReady
            case "migrating": return .migrating
            default: return .starting
            }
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
        case .portTaken: return PairAvailability(enabled: false, reason: "Quit the program that uses the hub's port.")
        case .failing: return PairAvailability(enabled: false, reason: "The hub must run to pair a phone.")
        case .starting: return PairAvailability(enabled: false, reason: "The hub is not answering yet.")
        case .migrating: return PairAvailability(enabled: false, reason: "Wait until the update is done. Do not stop the hub.")
        case .notReady: return PairAvailability(enabled: false, reason: "The hub cannot serve its history. See its log.")
        case .unavailable: return PairAvailability(enabled: false, reason: "The hub did not report. Try again shortly.")
        case .answering: return PairAvailability(enabled: true, reason: nil)
        }
    }

    static let answeringTitle = "Hub answering"

    /// The one line that says where the hub is. Management by another install is a separate entry, never part of
    /// this line, because it says nothing about whether the hub works.
    static func headline(_ snapshot: HubSnapshot) -> String {
        switch snapshot.readiness {
        case .notSetUp: "Hub not set up"
        case .stopped: "Hub stopped"
        case .checking: "Checking the hub…"
        case .portTaken: "Another program uses the hub's port"
        case .failing: "Hub stopped with an error, trying again"
        case .starting: "Hub starting, not answering yet"
        case .migrating: "Hub updating its database"
        case .notReady: "Hub answering, history not available"
        case .unavailable: "Hub loaded, status not available"
        case .answering: answeringTitle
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

    /// When the hub was last backed up, or that it never was. Nothing for a hub that did not report its devices
    /// either: one with managed history makes its copies another way.
    static func backupLine(_ snapshot: HubSnapshot) -> String? {
        guard let status = snapshot.status else { return nil }
        guard let text = status.lastBackup else { return status.devicesActive == nil ? nil : "No backup yet" }
        guard let date = ISO8601DateFormatter().date(from: text) else { return nil }
        return "Last backup: \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    /// The last line of the hub's log, cut to a width a menu can have; the whole line is its tooltip.
    static func logEntry(_ line: String) -> Entry {
        let title = line.count > logLineLimit ? String(line.prefix(logLineLimit)) + "…" : line
        return Entry(id: .note, title: "Log: \(title)", enabled: false, detail: line)
    }

    static let logLineLimit = 100

    /// What Quit does, said in the menu without hovering. It says that the hub runs, or does not, only when
    /// that is known: a loaded service may have no process.
    static func quitNote(_ snapshot: HubSnapshot) -> String {
        let neutral = "Quit closes this menu only. It does not change the hub."
        guard snapshot.read else { return neutral }
        if !snapshot.loaded { return "Quit closes this menu only. The hub is not running." }
        switch snapshot.readiness {
        case .answering, .notReady, .migrating: return "Quit closes this menu only. The hub keeps running."
        case .notSetUp, .stopped, .checking, .portTaken, .failing, .starting, .unavailable: return neutral
        }
    }

    /// The entries below the service ones: the log and data, removal, About and Quit.
    private static func closingEntries(_ snapshot: HubSnapshot, mayChangeService: Bool) -> [Entry] {
        var entries: [Entry] = [.separator]
        entries.append(Entry(id: .openLog, title: "Open Hub Log"))
        entries.append(Entry(id: .showData, title: "Show Hub Data in Finder"))
        entries.append(Entry(
            id: .removeService, title: "Remove Hub Service…",
            enabled: snapshot.installed && snapshot.foreignOwner == nil && mayChangeService))
        entries.append(Entry(
            id: .deleteData, title: "Delete Hub and Data…",
            enabled: snapshot.foreignOwner == nil && mayChangeService))
        entries.append(.separator)
        entries.append(Entry(id: .about, title: "About Trackex Hub"))
        entries.append(Entry(id: .quitNote, title: quitNote(snapshot), enabled: false))
        entries.append(Entry(id: .quit, title: "Quit Trackex Hub", keyEquivalent: "q"))
        return entries
    }

    static func make(_ snapshot: HubSnapshot, refreshing: Bool = false, now: Date = Date()) -> HubMenuPlan {
        var entries = [Entry(id: .note, title: headline(snapshot), enabled: false)]
        if snapshot.failing, snapshot.readiness != .answering, let line = snapshot.lastLogLine {
            entries.append(logEntry(line))
        }
        if let freshness = freshness(snapshot, refreshing: refreshing, now: now) {
            entries.append(Entry(id: .note, title: freshness, enabled: false))
        }
        if let status = snapshot.status {
            entries.append(Entry(id: .note, title: "Address: \(status.hubUrl)", enabled: false))
            entries += [devicesLine(snapshot), backupLine(snapshot)].compactMap { $0 }
                .map { Entry(id: .note, title: $0, enabled: false) }
        }
        entries.append(.separator)
        let pair = pairAvailability(snapshot)
        // A migrating hub must not be stopped or restarted, and its data must stay.
        let mayChangeService = snapshot.readiness != .migrating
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
            entries.append(Entry(
                id: .startOrStop, title: snapshot.loaded ? "Stop Hub" : "Start Hub", enabled: mayChangeService))
            entries.append(Entry(
                id: .keepAwake, title: "Keep Mac Awake While Hub Runs",
                enabled: snapshot.installed && mayChangeService, checked: snapshot.keepAwake))
        }
        entries += closingEntries(snapshot, mayChangeService: mayChangeService)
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
