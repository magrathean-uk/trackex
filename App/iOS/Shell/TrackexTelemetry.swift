import Foundation
import MagratheanTelemetry
import TrackexCore
import WatchConnectivity

/// Trackex's crash reports and usage statistics (magrathean-telemetry). Always on and anonymous; only Magrathean's
/// remote server switch can stop them (G, 17 December 2026).
enum TrackexTelemetry {
    /// GlitchTip project `trackex` on crash.magrathean.uk. A DSN is a public client key: it only lets the app submit.
    static let crashDSN = "https://f8950de6632c4a3b817bbf6968073e98@crash.magrathean.uk/5"

    /// The Umami website for `trackex` on data.magrathean.uk.
    static let websiteID = "fa4f0203-2961-4702-befb-edd5e00f0f7e"

    @MainActor
    static func start() {
        removeRetiredCrashStore()
        Telemetry.start(.init(
            app: "trackex", crashDSN: crashDSN,
            usage: .init(app: "trackex", appName: "Trackex", websiteID: websiteID)))
    }

    /// Call when the app comes to the foreground: counts the day's `active` and sends a due batch.
    @MainActor
    static func sceneBecameActive() {
        Telemetry.shared?.sceneBecameActive()
    }

    // MARK: Usage events (catalogue: stats-collector/catalogue.yaml)

    /// How the app is set up, once a day: whether a watch is paired, how many days of history the phone holds
    /// (bucketed), whether a hub is paired and whether GPX import was ever used. Never a location, zone, route,
    /// address or hub name. The hub's platform is not known to the app, so only "none" is ever reported for it.
    @MainActor
    static func recordSetup(hubPaired: Bool, demo: Bool, history: any HistoryReading) {
        guard !demo else { return }
        var data: [String: UsageValue] = ["gpx_import": .bool(UserDefaults.standard.bool(forKey: gpxImportKey))]
        if WCSession.isSupported(), WCSession.default.activationState == .activated {
            data["watch"] = .bool(WCSession.default.isPaired)
        }
        if !hubPaired { data["hub"] = "none" }
        Task { @MainActor in
            // The saved day index only: no hub request is made for this.
            let (start, end) = DaysModel.wholeIndex
            if let saved = await history.savedDays(from: start, to: end) {
                data["days"] = .string(daysBucket(saved.value.filter { $0.pointCount > 0 }.count))
            }
            Telemetry.daily("setup", data)
        }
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
