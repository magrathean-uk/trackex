import Foundation
import MagratheanTelemetry
import TrackexCore
import WatchConnectivity

/// The setup statistic one activation owes. The scene can become active before the store is open and before the
/// pairing was read; the statistic waits for both, or it would say that no hub is paired.
struct DueSetup {
    private var due = false

    mutating func sceneBecameActive() { due = true }

    /// True once for each activation, as soon as the pairing is known.
    mutating func take(pairingKnown: Bool) -> Bool {
        guard due, pairingKnown else { return false }
        due = false
        return true
    }
}

/// Trackex's crash reports and usage statistics (magrathean-telemetry). Always on and anonymous; only Magrathean's
/// remote server switch can stop them (G, 17 December 2026).
enum TrackexTelemetry {
    /// GlitchTip project `trackex` on crash.magrathean.uk. A DSN is a public client key: it only lets the app submit.
    static let crashDSN = "https://f8950de6632c4a3b817bbf6968073e98@crash.magrathean.uk/5"

    /// The Umami website for `trackex` on data.magrathean.uk.
    static let websiteID = "fa4f0203-2961-4702-befb-edd5e00f0f7e"

    private static let app = "trackex"

    /// The usage counts, not handed to `Telemetry`: Reset Trackex has to end a batch being sent (`stopSending`), and
    /// the counts follow the switch read by the scene, which a launch often does not read (`launchSwitchURL`).
    private static let usage = UsageReporter(
        configuration: .init(app: app, appName: "Trackex", websiteID: websiteID))
    @MainActor private static var sending: Task<Void, Never>?

    /// The folder in Application Support where the counts wait to be sent; Reset Trackex removes it.
    static let usageFolder = UsageReporter.defaultDirectory().lastPathComponent

    /// Starts crash reporting, on every launch. The usage counts wait for the scene (`sceneBecameActive`).
    @MainActor
    static func start() {
        removeRetiredCrashStore()
        let answered = RemoteSwitch(app: app).cachedState() != nil
        Telemetry.start(.init(
            app: app, crashDSN: crashDSN, remoteSwitchURL: launchSwitchURL(cached: answered)))
    }

    /// Where a launch reads the remote switch. `Telemetry` reads it at every start, and a start in the background
    /// often means that the owner has just left a place, so while the last answer still counts (24 hours) it is given
    /// an address nothing is sent to: a missing file, whose failed read falls back to that answer.
    static func launchSwitchURL(cached: Bool) -> URL {
        cached ? Bundle.main.bundleURL.appendingPathComponent("remote-switch-cached-answer") : RemoteSwitch.defaultURL
    }

    /// Call each time the app comes to the foreground, the first time after launch included: counts the day's `active`,
    /// reads the remote switch and sends a due batch. Nothing else counts the app as opened.
    @MainActor
    static func sceneBecameActive() {
        usage.recordFirstLaunch()
        usage.recordActive()
        guard sending == nil else { return }
        sending = Task { @MainActor in
            defer { sending = nil }
            let state = await RemoteSwitch(app: app).refresh()
            // Crash reporting follows the answer just kept.
            await Telemetry.shared?.refresh()
            await usage.sendDue(allowed: state.usage)
        }
    }

    /// Reset Trackex: ends a batch being sent, so nothing of it leaves the phone after the erase, and waits for the last
    /// count to be written, so it does not bring the erased folder back.
    @MainActor
    static func stopSending() async {
        sending?.cancel()
        await sending?.value
        await usage.finishWriting()
    }

    // MARK: Usage events (catalogue: stats-collector/catalogue.yaml)

    /// How the app is set up, once a day: whether a watch is paired, how many days of history the phone holds
    /// (bucketed), whether a hub is paired and whether GPX import was ever used. Never a location, zone, route,
    /// address or hub name. The hub's platform is not known to the app, so only "none" is ever reported for it.
    @MainActor
    static func recordSetup(hubPaired: Bool, demo: Bool, history: any HistoryReading) {
        guard !demo else { return }
        let gpxImport = UserDefaults.standard.bool(forKey: gpxImportKey)
        var watchPaired: Bool?
        if WCSession.isSupported(), WCSession.default.activationState == .activated {
            watchPaired = WCSession.default.isPaired
        }
        Task { @MainActor [watchPaired] in
            // The saved day index only: no hub request is made for this.
            let (start, end) = DaysModel.wholeIndex
            let days = await history.savedDays(from: start, to: end)?.value.filter { $0.pointCount > 0 }.count
            usage.daily("setup", setupData(
                gpxImport: gpxImport, watchPaired: watchPaired, hubPaired: hubPaired, days: days))
        }
    }

    /// The values of the `setup` event; what is not known is left out. Each text is one short token without a space
    /// or a dot: the package drops any other without a word.
    static func setupData(gpxImport: Bool, watchPaired: Bool?, hubPaired: Bool, days: Int?) -> [String: UsageValue] {
        var data: [String: UsageValue] = ["gpx_import": .bool(gpxImport)]
        if let watchPaired { data["watch"] = .bool(watchPaired) }
        if !hubPaired { data["hub"] = "none" }
        if let days { data["days"] = .string(daysBucket(days)) }
        return data
    }

    static func daysBucket(_ count: Int) -> String {
        switch count {
        case ...0: "0"
        case 1...7: "1-7"
        case 8...30: "8-30"
        case 31...365: "31-365"
        default: ">365"
        }
    }

    private static let gpxImportKey = "trackex.telemetry.gpxImportUsed"

    /// Marks that GPX import was used on this phone (no file name, date or content).
    static func noteGPXImportUsed() {
        UserDefaults.standard.set(true, forKey: gpxImportKey)
    }

    /// Before the crash backend, development builds kept MetricKit payloads in Application Support. Nothing reads
    /// them any more, so they are deleted once.
    private static func removeRetiredCrashStore() {
        let flag = "magrathean.telemetry.retiredCrashStoreRemoved"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: support.appendingPathComponent("CrashDiagnostics", isDirectory: true))
        }
    }
}
