import CoreLocation
import Foundation
import UIKit
import UserNotifications

/// Where each first-run permission stands, as far as onboarding needs to know.
enum PermissionAnswer: Sendable, Equatable {
    case notAsked
    case granted
    /// Answered, but less than trackex needs (Location While Using or imprecise).
    case limited
    case refused
}

/// The Location setting as iOS reports it now: the authorisation and the accuracy. The map's stop
/// banner reads it whenever the app becomes active.
struct LocationSetting: Sendable, Equatable {
    var authorisation: CLAuthorizationStatus
    var accuracy: CLAccuracyAuthorization

    /// Both steps of the Location question are behind it: Always (either accuracy) or refused. While Using is
    /// only the first step, so a relaunch after it shows page 3 again rather than taking it as done.
    var isAnsweredDefinitely: Bool {
        switch authorisation {
        case .authorizedAlways, .denied, .restricted: true
        default: false
        }
    }

    /// The launch argument the UI tests pass, followed by one of `always`, `whileUsing`, `off` or
    /// `preciseOff`, so they set the Location setting without driving the iOS Settings app.
    static let uiTestArgument = "-trackexUITestLocation"

    /// The setting the UI tests passed at launch; Debug builds only, so a release build always reads iOS.
    static func uiTestOverride(_ arguments: [String] = ProcessInfo.processInfo.arguments) -> LocationSetting? {
        #if DEBUG
        guard let index = arguments.firstIndex(of: uiTestArgument), arguments.indices.contains(index + 1) else {
            return nil
        }
        return LocationSetting(uiTestValue: arguments[index + 1])
        #else
        return nil
        #endif
    }
}

// In an extension so the struct keeps its memberwise initialiser.
extension LocationSetting {
    /// The setting a UI-test value names, or nil for any other value.
    init?(uiTestValue value: String) {
        switch value {
        case "always": self.init(authorisation: .authorizedAlways, accuracy: .fullAccuracy)
        case "whileUsing": self.init(authorisation: .authorizedWhenInUse, accuracy: .fullAccuracy)
        case "off": self.init(authorisation: .denied, accuracy: .fullAccuracy)
        case "preciseOff": self.init(authorisation: .authorizedAlways, accuracy: .reducedAccuracy)
        default: return nil
        }
    }
}

/// The two Location prompts, so the order Apple requires can be tested without iOS.
@MainActor
protocol LocationPrompting: AnyObject {
    var authorisation: CLAuthorizationStatus { get }
    /// Shows the When In Use prompt; returns once it was answered.
    func askWhenInUse() async
    /// Shows the Always upgrade prompt; returns once it was answered, or at once when iOS showed none.
    func askAlways() async
}

/// Apple's two-step for Always: When In Use first, then, only on While Using, the Always upgrade. Asking for
/// Always straight away gives a provisional Always whose real question iOS may show much later.
enum LocationTwoStep {
    @MainActor
    static func run(_ prompts: some LocationPrompting) async {
        if prompts.authorisation == .notDetermined { await prompts.askWhenInUse() }
        if prompts.authorisation == .authorizedWhenInUse { await prompts.askAlways() }
    }
}

/// The notification centre, as far as the permission question needs it. A seam: the app uses `system`.
struct NotificationPermission: Sendable {
    var read: @Sendable () async -> PermissionAnswer
    var ask: @Sendable () async -> Void

    static let system = NotificationPermission(
        read: {
            switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
            case .notDetermined: .notAsked
            case .denied: .refused
            default: .granted
            }
        },
        ask: { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) })
}

/// What each screen event reads of the notification answer and the checked stop, so that one activation has one
/// owner for each. `AppModel.sceneBecameActive` reads the notification answer and the tabs run the checked stop;
/// Settings reads only when it is entered, to reconcile what changed while it was away.
enum PermissionRefresh: Sendable {
    case tabsShown, tabsActivated, settingsEntered, settingsActivated

    @MainActor
    func run(
        checkStop: @MainActor () async -> Void, readNotifications: @MainActor () async -> Void = {}
    ) async {
        switch self {
        case .tabsShown, .tabsActivated:
            await checkStop()
        case .settingsEntered:
            await readNotifications()
            await checkStop()
        case .settingsActivated:
            break
        }
    }
}

/// Asks iOS for Location (When In Use, then Always) and notifications and reports the answers. The phone reads
/// no motion data (its recording follows location fixes), so it never asks for Motion & Fitness.
@MainActor
final class PermissionRequester: NSObject, CLLocationManagerDelegate, LocationPrompting {
    private let manager = CLLocationManager()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private let notifications: NotificationPermission
    /// The answer of the latest-begun read that has returned: the only answer this hands out.
    private var latest: (read: Int, answer: PermissionAnswer) = (0, .notAsked)
    /// The read in flight, shared by callers that arrive together (a cold entry has several).
    private var reading: (number: Int, answer: Task<PermissionAnswer, Never>)?
    /// How many reads have begun; a read's number orders it against the others.
    private var reads = 0
    /// A request has just read `latest`, so the caller that publishes it does not ask iOS a second time: true
    /// until the next `notificationAnswer()` or the next read begins. Never after an interrupted prompt.
    private var unpublished = false

    override convenience init() { self.init(notifications: .system) }

    init(notifications: NotificationPermission) {
        self.notifications = notifications
        super.init()
        manager.delegate = self
    }

    var authorisation: CLAuthorizationStatus { manager.authorizationStatus }

    /// This manager's setting (never the UI tests' override): what onboarding's resume reads.
    func locationSetting() -> LocationSetting {
        LocationSetting(authorisation: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
    }

    func locationAnswer() -> PermissionAnswer {
        switch manager.authorizationStatus {
        case .notDetermined: .notAsked
        case .authorizedAlways: manager.accuracyAuthorization == .fullAccuracy ? .granted : .limited
        case .authorizedWhenInUse: .limited
        default: .refused
        }
    }

    func notificationAnswer() async -> PermissionAnswer {
        if unpublished {
            unpublished = false
            return latest.answer
        }
        return await readNotifications()
    }

    /// Reads iOS, or joins the read in flight, and returns the latest answer: a read that returns after a
    /// later-begun one gets that one's answer, not its own.
    private func readNotifications() async -> PermissionAnswer {
        let current: (number: Int, answer: Task<PermissionAnswer, Never>)
        if let reading {
            current = reading
        } else {
            let notifications = notifications
            reads += 1
            current = (reads, Task { await notifications.read() })
            reading = current
            unpublished = false
        }
        let answer = await current.answer.value
        if reading?.number == current.number { reading = nil }
        if current.number > latest.read { latest = (current.number, answer) }
        return latest.answer
    }

    /// Shows the Location prompts in Apple's order (`LocationTwoStep`) and returns once both were answered.
    func requestLocation() async -> PermissionAnswer {
        await LocationTwoStep.run(self)
        return locationAnswer()
    }

    func askWhenInUse() async {
        guard manager.authorizationStatus == .notDetermined else { return }
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
            manager.requestWhenInUseAuthorization()
        }
    }

    /// The upgrade prompt shows at most once. It makes the app inactive while it is up, so: no resign within a
    /// second means iOS showed nothing; otherwise the answer is in once the app is active again (and the
    /// authorisation change, which can trail that, has arrived or a second has passed).
    func askAlways() async {
        guard manager.authorizationStatus == .authorizedWhenInUse else { return }
        let watch = PromptWatch()
        watch.start()
        defer { watch.stop() }
        manager.requestAlwaysAuthorization()
        guard await watch.waitForResign(timeout: .seconds(1)) else { return }
        await watch.waitForReturn()
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(1))
        while manager.authorizationStatus == .authorizedWhenInUse, clock.now < end {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func requestNotifications() async -> PermissionAnswer {
        await notifications.ask()
        // A read begun before the answer is not joined: it may not have it.
        reading = nil
        let answer = await readNotifications()
        unpublished = answer != .notAsked
        return answer
    }

    /// The current Location authorisation and accuracy, read from a fresh manager, or the UI tests' setting.
    static func currentLocationSetting() -> LocationSetting {
        if let override = LocationSetting.uiTestOverride() { return override }
        let manager = CLLocationManager()
        return LocationSetting(authorisation: manager.authorizationStatus, accuracy: manager.accuracyAuthorization)
    }

    static func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let determined = manager.authorizationStatus != .notDetermined
        // Delivered on the main run loop, where the manager was made.
        MainActor.assumeIsolated {
            guard determined else { return }
            let resumed = waiting
            waiting = []
            resumed.forEach { $0.resume() }
        }
    }
}

/// Watches the app go inactive (a system prompt is up) and active again (it was answered).
@MainActor
private final class PromptWatch {
    private var tokens: [NSObjectProtocol] = []
    private var resigned = false
    private var returned = false
    private var onResign: CheckedContinuation<Void, Never>?
    private var onReturn: CheckedContinuation<Void, Never>?

    func start() {
        let center = NotificationCenter.default
        tokens = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didResign() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.didReturn() }
            }
        ]
    }

    func stop() {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        resumeResign()
        resumeReturn()
    }

    /// True once the app went inactive; false when `timeout` passed first.
    func waitForResign(timeout: Duration) async -> Bool {
        if resigned { return true }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resumeResign()
        }
        await withCheckedContinuation { onResign = $0 }
        timer.cancel()
        return resigned
    }

    func waitForReturn() async {
        if returned { return }
        await withCheckedContinuation { onReturn = $0 }
    }

    private func didResign() {
        resigned = true
        resumeResign()
    }

    private func didReturn() {
        guard resigned else { return }
        returned = true
        resumeReturn()
    }

    private func resumeResign() {
        onResign?.resume()
        onResign = nil
    }

    private func resumeReturn() {
        onReturn?.resume()
        onReturn = nil
    }
}
