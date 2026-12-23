import Foundation
import MagratheanTelemetry
import TrackexCore
import TrackexUI
import UIKit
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

/// The one-time note about the crash reports and usage counts for people who updated. Only first run's Privacy
/// page names them, and an update never shows that page.
@MainActor
enum TelemetryNotice {
    /// Set once the note was answered, or once first run was seen to open at or before its Privacy page.
    static let settledKey = "trackex.telemetry.noticeSettled"

    /// Call once the shell is built and on every return to the front: the note waits for a window in front with
    /// nothing presented over it, and comes back until it is answered.
    static func showIfDue(_ model: AppModel) {
        guard !model.router.defaults.bool(forKey: settledKey) else { return }
        Task {
            if model.router.onboardingFinished {
                present(for: model)
                return
            }
            // First run can resume after the Privacy page (a pairing kept from before): then the note is still due.
            let facts = await model.onboardingFacts()
            let firstRun = OnboardingFlowState(saved: model.router.savedOnboarding, facts: facts)
            if firstRun.page.rawValue <= OnboardingPageID.privacy.rawValue { settle(model) }
        }
    }

    private static func settle(_ model: AppModel) {
        model.router.defaults.set(true, forKey: settledKey)
    }

    private static func present(for model: AppModel) {
        let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
        guard let root = scene?.keyWindow?.rootViewController, root.presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: OnboardingCopy.UpdateNotice.title, message: OnboardingCopy.UpdateNotice.message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: OnboardingCopy.Privacy.privacyNotice, style: .default) { _ in
            settle(model)
            UIApplication.shared.open(TrackexLegal.privacyURL)
        })
        alert.addAction(UIAlertAction(title: OnboardingCopy.UpdateNotice.dismiss, style: .cancel) { _ in settle(model) })
        root.present(alert, animated: true)
    }
}
